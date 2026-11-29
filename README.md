# Camera

`com.tab5os.camera`: a Tab5OS app, split out of the `tab5os` system image (see `tab5os/docs/app-split-plan.md`). History comes from `tab5os/firmware/sys/apps/camera/`.

## Develop

Until the `tab5` SDK CLI exists, use the tools in `tab5os` (checked out next to this repo):

```sh
../tab5os/tools/tbctl --host tab5-xxxx.local pair 123456
../tab5os/tools/tbctl run . --watch        # installs to /sd/apps and relaunches on save
../tab5os/tools/tbctl logs -f
```

## Package

```sh
../tab5os/tools/tbsign.py pack . -o camera.tba
../tab5os/tools/tbsign.py tba camera.tba
```

Copy `camera.tba` and `camera.tba.sig` to the SD card and install with App Manager (Ctrl+I).
