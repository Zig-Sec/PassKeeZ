const std = @import("std");
const TDatabase = @import("../Database.zig");
const misc = @import("misc.zig");
const kdbx = @import("kdbx");
const keylib = @import("keylib");
const Credential = keylib.ctap.authenticator.Credential;
const i18n = @import("../i18n.zig");
const Uuid = @import("uuid");
const cbor = @import("zbor");
const State = @import("../State.zig");

pub fn Database(
    path: []const u8,
    home: []const u8,
    pw: []const u8,
    allocator: std.mem.Allocator,
    io: std.Io,
) TDatabase.Error!TDatabase {
    return TDatabase{
        .path = allocator.dupe(u8, path) catch return error.OutOfMemory,
        .home = home,
        .pw = allocator.dupe(u8, pw) catch return error.OutOfMemory,
        .allocator = allocator,
        .io = io,
        .init = init,
        .deinit = deinit,
        .save = save,
        .getCredential = getCredential,
        .setCredential = setCredential,
        .deleteCredential = deleteCredential,
    };
}

fn init(self: *TDatabase) TDatabase.Error!void {
    var file = misc.openFile(self.io, self.path, self.home) catch |e| blk: {
        if (e == error.WouldBlock) {
            std.log.err("Cannot open database: ({any})", .{e});
            return error.WouldBlock;
        } else if (e == error.FileNotFound) {
            break :blk createDialog(self.allocator, self.io, self.path, self.home) catch |e2| {
                std.log.err("Cannot open database: ({any})", .{e2});
                return error.FileNotFound;
            };
        } else {
            std.log.err("Cannot open database: ({any})", .{e});
            return error.FileError;
        }
    };
    defer file.close(self.io);

    const stat_ = file.stat(self.io) catch null;
    if (stat_) |stat| {
        self.db_file_permissions = stat.permissions;
    }

    var buffer: [1024]u8 = undefined;
    var reader = file.reader(self.io, &buffer);

    const db = try self.allocator.create(kdbx.Database);
    errdefer self.allocator.destroy(db);

    const db_key = kdbx.DatabaseKey{
        .password = try self.allocator.dupe(u8, self.pw),
        .allocator = self.allocator,
    };
    defer db_key.deinit();

    db.* = kdbx.Database.open(&reader.interface, self.allocator, self.io, .{
        .key = db_key,
    }) catch |e| {
        std.log.err("unable to decrypt database {any}", .{e});
        return error.DatabaseError;
    };

    self.db = db;
}

fn deinit(self: *const TDatabase) void {
    if (self.db) |db| {
        var db_ = @as(*kdbx.Database, @ptrCast(@alignCast(db)));
        db_.deinit();
        self.allocator.destroy(db_);
    }
    self.allocator.free(self.path);
    std.crypto.secureZero(u8, @constCast(self.pw));
    self.allocator.free(self.pw);
}

fn save(self: *const TDatabase) TDatabase.Error!void {
    var db = @as(*kdbx.Database, @ptrCast(@alignCast(self.db.?)));

    var raw = std.Io.Writer.Allocating.init(self.allocator);
    defer raw.deinit();

    const db_key = kdbx.DatabaseKey{
        .password = try self.allocator.dupe(u8, self.pw),
        .allocator = self.allocator,
    };
    defer db_key.deinit();

    db.save(
        &raw.writer,
        db_key,
        self.allocator,
        self.io,
    ) catch |e| {
        std.log.err("Cannot to seal database: {any}", .{e});
        return error.DatabaseError;
    };

    misc.writeFile(
        self.allocator,
        self.io,
        self.path,
        raw.written(),
        self.home,
        self.db_file_permissions,
    ) catch |e| {
        std.log.err("Cannot to save database: {any}", .{e});
        return error.DatabaseError;
    };
}

fn deleteCredential(
    self: *const TDatabase,
    urn: [36]u8,
) TDatabase.Error!void {
    const db = @as(*kdbx.Database, @ptrCast(@alignCast(self.db.?)));

    const grp = db.body.root.getGroupByName("Passkeys") orelse return;
    const id = Uuid.urn.deserialize(&urn) catch return;

    var e1 = grp.removeEntryByUuid(id);
    if (e1) |*e1_| e1_.deinit();

    // persist data
    save(self) catch {
        return error.Other;
    };
}

fn getCredential(
    self: *const TDatabase,
    rp_id: ?[]const u8,
    rp_id_hash: ?[32]u8,
    idx: *usize,
    aexternal: std.mem.Allocator,
) TDatabase.Error!Credential {
    const db: *kdbx.Database = @as(*kdbx.Database, @ptrCast(@alignCast(self.db.?)));

    const grp = db.body.root.getGroupByName("Passkeys") orelse return error.DatabaseError;
    while (grp.entries.items.len > idx.*) {
        const entry = &grp.entries.items[idx.*];
        idx.* += 1;

        if (!entry.isValidKeePassXCPasskey()) continue;

        if (rp_id) |rpId| {
            if (std.mem.eql(u8, entry.get("KPEX_PASSKEY_RELYING_PARTY").?, rpId)) {
                return credentialFromEntry(
                    entry,
                    self.allocator,
                    aexternal,
                ) catch |e| {
                    std.log.err("Entry is not a KeePassXC passkey ({any})", .{e});
                    continue;
                };
            }
        } else if (rp_id_hash) |hash| {
            var digest: [32]u8 = @splat(0);
            const url = entry.get("KPEX_PASSKEY_RELYING_PARTY").?;
            std.crypto.hash.sha2.Sha256.hash(url, &digest, .{});

            if (std.mem.eql(u8, &hash, &digest)) {
                return credentialFromEntry(
                    entry,
                    self.allocator,
                    aexternal,
                ) catch |e| {
                    std.log.err("Entry is not a KeePassXC passkey ({any})", .{e});
                    continue;
                };
            }
        } else {
            return credentialFromEntry(
                entry,
                self.allocator,
                aexternal,
            ) catch |e| {
                std.log.err("Entry is not a KeePassXC passkey ({any})", .{e});
                continue;
            };
        }
    }

    return error.DoesNotExist;
}

fn setCredential(
    self: *const TDatabase,
    data: Credential,
) TDatabase.Error!void {
    const db: *kdbx.Database = @as(*kdbx.Database, @ptrCast(@alignCast(self.db.?)));

    const grp = db.body.root.getGroupByName("Passkeys") orelse return error.DatabaseError;

    var cred_id = std.Io.Writer.Allocating.init(self.allocator);
    defer cred_id.deinit();
    writeBase64Url(&cred_id.writer, data.id, self.allocator) catch |e| {
        std.log.err("failed to base64 encode '{x}' ({any})", .{ data.id, e });
        return error.Other;
    };

    const e = if (grp.getEntryByValue("KPEX_PASSKEY_CREDENTIAL_ID", cred_id.written())) |e| e else blk: {
        const e = grp.createEntry(self.io) catch {
            std.log.err("unable to create new entry", .{});
            return error.Other;
        };
        break :blk e;
    };
    errdefer {
        var e_ = grp.removeEntryByValue("KPEX_PASSKEY_CREDENTIAL_ID", cred_id.written());
        if (e_) |*e__| e__.deinit();
    }

    const pem_key = switch (data.key.alg) {
        .Es256 => blk: {
            if (data.key.d == null or data.key.d.?.len != std.crypto.sign.ecdsa.EcdsaP256Sha256.SecretKey.encoded_length) return error.InvalidKeyLength;

            const priv = std.crypto.sign.ecdsa.EcdsaP256Sha256.SecretKey.fromBytes(data.key.d.?[0..std.crypto.sign.ecdsa.EcdsaP256Sha256.SecretKey.encoded_length].*) catch return error.Other;
            const kp = std.crypto.sign.ecdsa.EcdsaP256Sha256.KeyPair.fromSecretKey(priv) catch return error.Other;

            const pem_key = try kdbx.pem.pemFromKey(kp, self.allocator);
            break :blk pem_key;
        },
        .@"ML-DSA-44" => blk: {
            const seed = data.key.priv orelse return TDatabase.Error.NoKey;
            if (seed.len != 32) return error.InvalidKeyLength;

            const asn1 = kdbx.pem.asn1FromMlDsaSeed(seed[0..32].*, .MLDSA44);

            break :blk try kdbx.pem.pemFromAsn1(asn1[0..], self.allocator);
        },
        .@"ML-DSA-65" => blk: {
            const seed = data.key.priv orelse return TDatabase.Error.NoKey;
            if (seed.len != 32) return error.InvalidKeyLength;

            const asn1 = kdbx.pem.asn1FromMlDsaSeed(seed[0..32].*, .MLDSA65);

            break :blk try kdbx.pem.pemFromAsn1(asn1[0..], self.allocator);
        },
        .@"ML-DSA-87" => blk: {
            const seed = data.key.priv orelse return TDatabase.Error.NoKey;
            if (seed.len != 32) return error.InvalidKeyLength;

            const asn1 = kdbx.pem.asn1FromMlDsaSeed(seed[0..32].*, .MLDSA87);

            break :blk try kdbx.pem.pemFromAsn1(asn1[0..], self.allocator);
        },
        else => return error.InvalidCipherSuite,
    };
    defer self.allocator.free(pem_key);

    // When overwriting an existing credential, the entry already owns a tags
    // string. `setKeePassXCPasskeyValues` replaces it without freeing it first.
    if (e.tags) |tags| {
        self.allocator.free(tags);
        e.tags = null;
    }

    e.setKeePassXCPasskeyValues(
        self.io,
        data.id,
        data.rp.id,
        if (data.user.name) |name| name else "",
        data.user.id,
        pem_key,
        data.cred_random_with_uv,
    ) catch return TDatabase.Error.DatabaseError;

    // persist data
    save(self) catch {
        return error.Other;
    };
}

// ----------------- Helper ----------------------

pub fn createDialog(allocator: std.mem.Allocator, io: std.Io, path: []const u8, home: []const u8) !std.Io.File {
    const r1 = std.process.run(allocator, io, .{
        .argv = &.{
            "zigenity",
            "--question",
            "--window-icon=/usr/share/passkeez/passkeez.png",
            "--icon=/usr/share/passkeez/passkeez-question.png",
            i18n.get(State.get().conf.lang).no_database_title,
            i18n.get(State.get().conf.lang).no_database,
        },
    }) catch |e| {
        std.log.err("unable to execute zigenity ({any})", .{e});
        return error.Other;
    };

    defer {
        allocator.free(r1.stdout);
        allocator.free(r1.stderr);
    }

    switch (r1.term.exited) {
        0 => {},
        else => return error.CreateDbRejected,
    }

    outer: while (true) {
        var r2 = std.process.run(allocator, io, .{
            .argv = &.{
                "zigenity",
                "--password",
                "--window-icon=/usr/share/passkeez/passkeez.png",
                i18n.get(State.get().conf.lang).new_database_title,
                i18n.get(State.get().conf.lang).new_database,
                i18n.get(State.get().conf.lang).new_database_ok,
                "--cancel-label=Cancel",
            },
        }) catch |e| {
            std.log.err("unable to execute zigenity ({any})", .{e});
            return error.Other;
        };
        defer {
            allocator.free(r2.stdout);
            allocator.free(r2.stderr);
        }

        switch (r2.term.exited) {
            0 => {
                //std.debug.print("{s}", .{r2.stdout});
                const pw1 = r2.stdout[0 .. r2.stdout.len - 1];

                if (pw1.len < 8) {
                    const r = std.process.run(allocator, io, .{
                        .argv = &.{
                            "zigenity",
                            "--question",
                            "--window-icon=/usr/share/passkeez/passkeez.png",
                            "--icon=/usr/share/passkeez/passkeez-error.png",
                            "--text=Password must be 8 characters long",
                            "--title=PassKeeZ: Error",
                            "--timeout=15",
                            "--switch-cancel",
                            "--ok-label=Ok",
                        },
                    }) catch |e| {
                        std.log.err("unable to execute zigenity ({any})", .{e});
                        return error.Other;
                    };
                    defer {
                        allocator.free(r.stdout);
                        allocator.free(r.stderr);
                    }
                    continue :outer;
                }

                var database = kdbx.Database.new(allocator, io, .{
                    .generator = "PassKeeZ",
                    .name = "PassKeeZ Database",
                }) catch |e| {
                    std.log.err("Cannot create database: {any}", .{e});
                    return error.DatabaseError;
                };
                defer database.deinit();

                const grp = kdbx.Group.new("Passkeys", allocator, io) catch |e| {
                    std.log.err("Cannot create group: {any}", .{e});
                    return error.DatabaseError;
                };
                database.body.root.addGroup(grp) catch |e| {
                    std.log.err("Cannot create group: {any}", .{e});
                    return error.DatabaseError;
                };

                const db_key = kdbx.DatabaseKey{
                    .password = try allocator.dupe(u8, pw1),
                    .allocator = allocator,
                };
                defer db_key.deinit();

                var raw = std.Io.Writer.Allocating.init(allocator);
                defer raw.deinit();

                database.save(
                    &raw.writer,
                    db_key,
                    allocator,
                    io,
                ) catch |e| {
                    std.log.err("Cannot seal database: {any}", .{e});
                    return error.DatabaseError;
                };

                const f_db = misc.createFile(io, path, home) catch |e| {
                    std.log.err("Cannot create new database file: {any}", .{e});
                    return error.FileError;
                };
                errdefer f_db.close(io);

                var writer = f_db.writer(io, &.{});
                writer.interface.writeAll(raw.written()) catch |e| {
                    std.log.err("Cannot write to database: {any}", .{e});
                    return error.DatabaseError;
                };

                const r = std.process.run(allocator, io, .{
                    .argv = &.{
                        "zigenity",
                        "--question",
                        "--window-icon=/usr/share/passkeez/passkeez.png",
                        "--icon=/usr/share/passkeez/passkeez-ok.png",
                        i18n.get(State.get().conf.lang).database_created,
                        i18n.get(State.get().conf.lang).database_created_title,
                        "--timeout=15",
                        "--switch-cancel",
                        "--ok-label=Ok",
                    },
                }) catch |e| {
                    std.log.err("Cannot execute zigenity: {any}", .{e});
                    return error.Other;
                };
                defer {
                    allocator.free(r.stdout);
                    allocator.free(r.stderr);
                }

                return f_db;
            },
            else => return error.CreateDbRejected,
        }
    }
}

//fn fixCredential(
//    entry: *kdbx.Entry,
//    allocator: std.mem.Allocator,
//    io: std.Io,
//) !bool {
//    // we checked that both are not null before
//    const cred_id = entry.get("KPEX_PASSKEY_CREDENTIAL_ID").?;
//    const user_handle = entry.get("KPEX_PASSKEY_USER_HANDLE").?;
//
//    _ = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(cred_id) catch {
//        var cred_id_new = std.Io.Writer.Allocating.init(allocator);
//        defer cred_id_new.deinit();
//        try writeBase64Url(&cred_id_new.writer, cred_id, allocator);
//        try entry.set(io, "KPEX_PASSKEY_CREDENTIAL_ID", cred_id_new.written(), true);
//
//        // #################################################################
//        const l = std.base64.standard.Decoder.calcSizeForSlice(user_handle) catch return true;
//        const uid_ = try allocator.alloc(u8, l);
//        defer allocator.free(uid_);
//        try std.base64.standard.Decoder.decode(uid_, user_handle);
//
//        var uid = std.Io.Writer.Allocating.init(allocator);
//        defer uid.deinit();
//        try writeBase64Url(&uid.writer, uid_, allocator);
//
//        try entry.set(io, "KPEX_PASSKEY_USER_HANDLE", uid.written(), true);
//
//        // #################################################################
//
//        return true;
//    };
//
//    return false;
//}
//
//pub fn writeBase64Url(out: *std.Io.Writer, in: []const u8, allocator: std.mem.Allocator) !void {
//    const l = std.base64.url_safe_no_pad.Encoder.calcSize(in.len);
//    const m = try allocator.alloc(u8, l);
//    defer {
//        std.crypto.secureZero(u8, m);
//        allocator.free(m);
//    }
//    _ = std.base64.url_safe_no_pad.Encoder.encode(m, in);
//    try out.writeAll(m);
//}

fn credentialFromEntry(
    entry: *const kdbx.Entry,
    allocator: std.mem.Allocator,
    aexternal: std.mem.Allocator,
) !keylib.ctap.authenticator.Credential {
    // we have already verified that this is a valid KeePassXC passkey

    const pem_key = entry.get("KPEX_PASSKEY_PRIVATE_KEY_PEM").?;
    const k_ = kdbx.pem.asymmetricKeyPairFromPem(pem_key, allocator) catch return error.InvalidKey;

    const k: cbor.cose.Key = blk: switch (k_) {
        .EcdsaP256Sha256 => |k| try cbor.cose.Key.fromP256PrivPub(
            .Es256,
            k.secret_key,
            k.public_key,
            aexternal,
        ),
        .MLDSA44 => |k| {
            break :blk .{
                .kty = .AKP,
                .alg = .@"ML-DSA-44",
                .priv = try allocator.dupe(u8, &k),
            };
        },
        .MLDSA65 => |k| {
            break :blk .{
                .kty = .AKP,
                .alg = .@"ML-DSA-65",
                .priv = try allocator.dupe(u8, &k),
            };
        },
        .MLDSA87 => |k| {
            break :blk .{
                .kty = .AKP,
                .alg = .@"ML-DSA-87",
                .priv = try allocator.dupe(u8, &k),
            };
        },
    };
    errdefer k.deinit(aexternal);

    const cred_id = entry.get("KPEX_PASSKEY_CREDENTIAL_ID").?;
    const user_name = entry.get("KPEX_PASSKEY_USERNAME").?;
    const user_handle = entry.get("KPEX_PASSKEY_USER_HANDLE").?;
    const rp_id = entry.get("KPEX_PASSKEY_RELYING_PARTY").?;

    var uid: ?[]u8 = null;
    defer {
        if (uid) |uid_| {
            std.crypto.secureZero(u8, uid_);
            allocator.free(uid_);
        }
    }

    var l = try std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(user_handle);
    uid = try allocator.alloc(u8, l);
    std.base64.url_safe_no_pad.Decoder.decode(uid.?, user_handle) catch {
        allocator.free(uid.?);
        uid = null;

        l = try std.base64.standard.Decoder.calcSizeForSlice(user_handle);
        uid = try allocator.alloc(u8, l);
        std.base64.standard.Decoder.decode(uid.?, user_handle) catch {
            return error.UserHandleBase64DecodingFailed;
        };
    };

    //var url_safe: bool = false;
    //var l = std.base64.standard.Decoder.calcSizeForSlice(user_handle) catch blk: {
    //    const l = try std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(user_handle);
    //    url_safe = true;
    //    break :blk l;
    //};

    //const uid = try allocator.alloc(u8, l);
    //defer {
    //    std.crypto.secureZero(u8, uid);
    //    allocator.free(uid);
    //}

    //if (url_safe) {
    //    try std.base64.url_safe_no_pad.Decoder.decode(uid, user_handle);
    //} else {
    //    try std.base64.standard.Decoder.decode(uid, user_handle);
    //}

    const @"2026-08-07 10:30 UTC (KDBX time)" = 63921655417;

    const cid = if (entry.times.creation_time < @"2026-08-07 10:30 UTC (KDBX time)") blk: {
        std.log.debug("old credential with cred_id: {x}", .{cred_id});
        break :blk try aexternal.dupe(u8, cred_id);
    } else blk: {
        l = try std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(cred_id);
        const cred_id_ = try aexternal.alloc(u8, l);
        try std.base64.url_safe_no_pad.Decoder.decode(cred_id_, cred_id);
        std.log.debug("new credential with cred_id: {x}", .{cred_id_});
        break :blk cred_id_;
    };
    errdefer {
        std.crypto.secureZero(u8, cid);
        aexternal.free(cid);
    }

    var prf_key: ?[32]u8 = if (entry.get("KPEX_PASSKEY_PRF")) |prf_key| blk: {
        const len = try std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(prf_key);
        if (len != 32) {
            std.log.err("decoding credential '{x}': expected prf key len of 32 but got '{d}'", .{ cid, len });
            return error.PrfKeyDecoding;
        }
        var prf_key_: [32]u8 = @splat(0);
        try std.base64.url_safe_no_pad.Decoder.decode(&prf_key_, prf_key);
        break :blk prf_key_;
    } else null;
    errdefer if (prf_key) |*v| {
        std.crypto.secureZero(u8, v);
    };

    return .{
        .id = cid,
        .user = try keylib.common.User.new(uid.?, user_name, user_name, aexternal),
        .rp = try keylib.common.RelyingParty.new(rp_id, null, aexternal),
        .sign_count = 0,
        .key = k,
        .created = 0,
        .discoverable = true,
        .policy = .userVerificationRequired, // authenticators may choose a higher verification level
        .be = entry.getKpexBe(),
        .bs = entry.getKpexBs(),
        .cred_random_with_uv = prf_key,
    };
}

pub fn writeBase64Url(out: *std.Io.Writer, in: []const u8, allocator: std.mem.Allocator) !void {
    const l = std.base64.url_safe_no_pad.Encoder.calcSize(in.len);
    const m = try allocator.alloc(u8, l);
    defer {
        std.crypto.secureZero(u8, m);
        allocator.free(m);
    }
    _ = std.base64.url_safe_no_pad.Encoder.encode(m, in);
    try out.writeAll(m);
}
