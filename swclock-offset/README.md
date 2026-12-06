# swclock-offset

Debian packaging for [swclock-offset 0.3.0](https://gitlab.nura.eco/nura/swclock-offset/-/tags/0.3.0).
`COMMIT` pins the upstream source used by this overlay.

The package saves the difference between the system clock and the read-only
RTC under `/var/lib/swclock-offset/`, then restores the system clock from the
current RTC count and that difference on the next boot. It installs the
upstream shell commands and systemd units; OpenRC scripts are not installed.
Network time remains responsible for initial synchronization and drift correction.
The local patch validates stored values, detects an RTC count moving backwards,
and writes the offset atomically only after NTP has synchronized the system.
The package's boot drop-in loads `rtc-pm8xxx`, restores the fake-hwclock date
as a fallback, then runs the offset restore command. Its dependencies are
declared here, independently of `marble-device-support`.

Overlay this directory onto a clean upstream source tree, keeping its
`Makefile`, `src/` and `systemd/` directories, then build:

```sh
dpkg-buildpackage -b -us -uc
```

Package installation enables `swclock-offset-boot.service`,
`swclock-offset-shutdown.service` and `swclock-offset-save.timer` without
starting them. Upgrades do not stop, start or restart these units. The saved
offset is read on the next boot; the timer and normal shutdown use the same
save command. Removal stops the units without invoking the restore or save
command; purge removes their recorded enablement. Existing offset data is
preserved on removal and purge.
