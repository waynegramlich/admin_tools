# Kubuntu / KDE Notes

A running log of KDE Plasma issues and how they were fixed.

Environment when first written: Kubuntu with KDE 26.04.1 (Plasma 6.6.7), Wayland session.

---

## 1. Session "logs out" after a short idle timeout

**Date:** 2026-12-02

### Symptom

After a couple of minutes without input, the desktop goes to a password prompt, so it
looks like you have been logged out.

### Cause

This is not a real logout. Applications keep running, so it is the **screen locker**
(`kscreenlocker`). In `~/.config/kscreenlockerrc` the `Autolock` key was marked
`Autolock[$d]`. The `[$d]` flag deletes any user value, which put it back to the default
(`true`). Together with `Timeout=2`, the screen locked after 2 minutes of idle time. The
upgrade's `kscreenlocker.upd` migration most likely reset it.

Before:

```ini
[Daemon]
Autolock[$d]
Timeout=2
```

### Fix

The goal is no automatic lock at all: none after idle time, and none after suspend or
lid close.

GUI: **System Settings → Security & Privacy → Screen Locking**.
- Set **Lock screen automatically** to **Never**.
- Uncheck **Lock after waking from sleep**.

Command line (same result):

```bash
kwriteconfig6 --file kscreenlockerrc --group Daemon --key Autolock false
kwriteconfig6 --file kscreenlockerrc --group Daemon --key LockOnResume false
qdbus6 org.freedesktop.ScreenSaver /ScreenSaver configure   # reload without re-login
```

After:

```ini
[Daemon]
Autolock=false
LockOnResume=false
Timeout=2
```

Verify:

```bash
kreadconfig6 --file kscreenlockerrc --group Daemon --key Autolock       # -> false
kreadconfig6 --file kscreenlockerrc --group Daemon --key LockOnResume   # -> false
```

Locking by hand (Meta+L) still works.

### Other settings checked (not the cause)

- **Power management** (`~/.config/powerdevilrc`): on AC, `AutoSuspendAction=0` (do
  nothing), so there is no idle suspend. Dim and display-off are disabled.
- **systemd-logind** (`/etc/systemd/logind.conf`): no `IdleAction` is set.
- **Low battery profile** (`powermanagementprofilesrc`, legacy Plasma 5 file): it
  suspends after 5 minutes idle at low battery. That only applies on battery power.

### If it comes back

Check `~/.config/kscreenlockerrc` for `Autolock[$d]` or `LockOnResume[$d]`. A future
`kscreenlocker.upd` migration could reset it.
