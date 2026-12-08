[![CI](https://github.com/allyourcodebase/libexpat/actions/workflows/ci.yaml/badge.svg)](https://github.com/allyourcodebase/libexpat/actions)

# Expat

This is [Expat](https://github.com/libexpat/libexpat), packaged for [Zig](https://ziglang.org/).

## Installation

First, update your `build.zig.zon`:

```
# Initialize a `zig build` project if you haven't already
zig init
zig fetch --save git+https://github.com/allyourcodebase/libexpat.git#2.7.1-3
```

You can then import `expat` in your `build.zig` with:

```zig
const expat_dependency = b.dependency("expat", .{
    .target = target,
    .optimize = optimize,
});
your_exe.linkLibrary(expat_dependency.artifact("expat"));
```

## Hys compatibility patch

Snapshot of the local `../libexpat` fork, based on paulilaaso/libexpat commit 9b6452b686ec5ffc911530b6afbdddf4baa8e4b1.
For Zig 0.17.1, run steps use `addPassthruArgs()` instead of `b.args`.
The Expat source revision and hash are unchanged.
