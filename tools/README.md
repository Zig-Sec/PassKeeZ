# Tools

## Create an .DEB package

For `x86_64`/ `amd64` run:
```bash
zig build apt-package -Doptimize=ReleaseSmall -Dtarget=x86_64-linux-musl
```

> For a quick intro to .deb packages see: [https://earthly.dev/blog/creating-and-hosting-your-own-deb-packages-and-apt-repo/](https://earthly.dev/blog/creating-and-hosting-your-own-deb-packages-and-apt-repo/).

