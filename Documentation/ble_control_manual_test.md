# Bluetooth LE control: manual test

*Last updated: 2026-12-13*

None of the CoreBluetooth code has run against a real unit yet. The automated tests drive a fake central, so this script is the first real check. Console tries USB first, then Wi-Fi, then Bluetooth. A tester therefore reaches Bluetooth only with USB data gone and Wi-Fi control either off or out of reach. There is no override for this, by design.

Losing USB data is a disconnect. Console does not carry on over Bluetooth or Wi-Fi in place; it reconnects the way it connects any unit that appears, and only while no other device is picked. Handovers between Wi-Fi and Bluetooth, and from either to USB, still happen in place.

## Before you start

- **Unit.** A radio build of DSPi firmware from `release/v1.1.7` or later, which answers `RADIO.BLE_STATUS`. Keep a USB power source that carries no data, such as a phone charger or a data-blocker, so the unit stays powered when the data cable comes out.
- **App.** Build the Debug scheme and launch the app from `~/Library/Developer/Xcode/DerivedData/DSPi_Console-cvpmzxvwvktquydvedghsjeqvywn/Build/Products/Debug/DSPi Console.app`. The suffix after `DSPi_Console-` can change if the project moves. Run only one copy of Console.
- **Clean permission.** To see the first-run prompt again, run `tccutil reset BluetoothAlways WeebLabs.DSPi-Console` before launching.
- **Log.** Keep this running in a Terminal window for the whole session. Attach its output to any failure report.

  ```
  log stream --level info --predicate 'subsystem == "WeebLabs.DSPi-Console" AND category IN {"ble", "link", "wifi"}'
  ```

  For a report after the fact, use `log show --last 30m --info` with the same predicate.

## Steps

### First enable and the permission prompt

1. Connect the unit over USB and open Settings, then Wireless. The section header reads **Wireless Control** and shows an **Enable Bluetooth Control** switch with a **Disabled** pill.
2. Turn **Enable Bluetooth Control** on. The pill becomes **Active** within a second or two. If no access token was set, Console sets one. If another Mac set the token, Console asks before replacing it.
3. macOS asks whether DSPi Console may use Bluetooth, giving the reason "DSPi Console uses Bluetooth to control your DSPi when it is out of reach of USB and Wi-Fi." Click **Allow**. The prompt appears only the first time any unit has Bluetooth control on. The log shows `ble control: 1 unit(s) have it on; scanning` and `ble radio poweredOn`.
4. Within about 15 s the log shows `identifying` and then `is <serial>`. That is Console matching the advertiser to this unit. It happens once per unit per Mac.
5. Leave **Enable Wi-Fi Control** off for the next section. With only Bluetooth on, the open-mode row reads **Allow Any Console Over Bluetooth**.

### USB unplug, then Bluetooth

6. Swap the USB data cable for the power-only source. Console shows the unit disconnected, as for any unplug, with no notice. Within about 20 s, once it sees the unit advertising, it reconnects over Bluetooth by itself and the connection indicator shows a Bluetooth rune. Hovering the rune shows "Reached over Bluetooth. Meters update 4 times a second."
7. Move a gain or EQ control. The change is heard, and the control does not spring back. Meters move smoothly, a little slower than over USB.
8. Open Settings, then Wireless. The banner reads "Connect the device over USB to change wireless settings. Changes made over Bluetooth could cut off the connection they travel on." Every control is disabled.
9. Leave the unit untouched for 60 s. The link stays up, with no notice and no rune change. Console's keepalive beats the unit's 30 s idle disconnect.

### Wi-Fi return (handover back)

10. Plug USB data back in, turn **Enable Wi-Fi Control** on, then unplug USB data again. Console disconnects, then reconnects and settles on Wi-Fi, not Bluetooth, because Wi-Fi comes first when it answers. If Bluetooth is seen first, Console moves to Wi-Fi a moment later with the notice **Back on Wi-Fi.** The open-mode row, seen over USB, read **Allow Any Console Over Wi-Fi or Bluetooth**.
11. Turn off Wi-Fi on the Mac. Within several seconds the notice reads **Wi-Fi lost. Continuing over Bluetooth.** and the Bluetooth rune shows.
12. Turn the Mac's Wi-Fi back on. Once the unit answers on Wi-Fi again, the notice reads **Back on Wi-Fi.** The log shows `Wi-Fi answered, moving off Bluetooth`. Controls keep working with no gap you can hear, because Console takes Wi-Fi before letting Bluetooth go.

### USB return

13. With Console on Bluetooth (repeat step 11 if needed), plug USB data back in. The notice reads **Back on USB.** and the Bluetooth rune goes away.
14. Read `RADIO.BLE_STATUS` (see below). `connected` is false and `advertising` is true. Console has let Bluetooth go.

### Bluetooth off on the Mac

15. Get onto Bluetooth again (Wi-Fi control off, USB data out). Turn Bluetooth off in Control Center. Console reports **Lost contact with the device over Bluetooth.** The log shows `ble radio poweredOff`. No macOS alert asks you to turn Bluetooth on.
16. Plug USB data in and open Settings, then Wireless. Under the Bluetooth switch a row reads "Bluetooth is off on this Mac."
17. Turn Bluetooth back on. That row disappears. With USB data out again, Console reconnects over Bluetooth by itself within about 20 s.

### Permission denied

18. In System Settings, open Privacy & Security, then Bluetooth, and turn DSPi Console off. Relaunch Console if macOS asks.
19. Connect over USB and open Settings, then Wireless. A row reads "Console is not allowed to use Bluetooth on this Mac." with **Open Settings**. That button opens the Bluetooth privacy pane. With USB data out, Console does not reach the unit over Bluetooth and shows no other error.
20. Turn the permission back on. The row disappears, and the Bluetooth path works again.

### Quitting Console

21. While Console is on Bluetooth, quit it with Command-Q. Within a few seconds the unit advertises again. Check from another terminal with `python tools/radio/ble_ctrl.py scan` (see below), which lists the unit. A phone app such as nRF Connect or LightBlue also shows it. If the unit only reappears after about 30 s, Console's BYE did not land, and the unit fell back to its idle timeout.

### Full preset load and bulk sync over Bluetooth

22. Launch Console with only Bluetooth available. Attaching reads every parameter in 256-byte chunks (24 of them). The UI fills in and matches the unit. It takes longer than over USB, but it should finish within a few seconds. Console gives it 15 s before failing.
23. Load a different preset slot. Every control updates to the new preset with no stale values. Load the first slot again and check it comes back exactly.
24. Run File, then **Import Device Configuration...**, with a configuration saved earlier. It applies with no error report, and the result matches the file. This sends hundreds of single SETs, so it is the heaviest Bluetooth workload in the app.
25. Repeat step 23 while music plays over Bluetooth audio (A2DP) from a phone. It should still finish, perhaps more slowly. This combination is untested in firmware.

### Control lag

*Added 2026-12-13*

26. On Bluetooth, with music playing and the meters moving, drag the sidebar volume slider (Master Volume mode) from bottom to top over about 3 s, then let go. The level stops changing within a fraction of a second of letting go. It does not keep creeping for seconds afterwards.
27. Do the same with an EQ band's gain on a channel page. It behaves the same way.
28. The log shows one line every 5 s at most while you drag. For example:

    ```
    command queue: 92 writes (78 superseded), queue depth max 6, 15 requests, round trip mean 62 ms, max 95 ms
    ```

    The round trip should sit near 60 ms. It can be higher while a phone streams Bluetooth audio. Most writes should be superseded, because only the newest value of a dragged control is sent. The depth stays in single figures or low tens and drops back to 0 or 1 once you let go. A depth that keeps climbing during the drag means writes are being sent one by one again.

### A returning unit does not take over

*Added 2026-12-13*

29. This needs a second device: another DSPi on USB, on Wi-Fi or through a hub. With Console on the unit over USB, swap its data cable for the power-only source, then pick the second device straight away, before the unit reconnects.
30. Wait 30 s. The unit appears in the device picker over Bluetooth (or Wi-Fi), but Console stays on the second device. Plugging the unit's USB data back in lists it on USB and still does not switch.
31. With two units on USB and Console on the first, unplug the first. Console switches to the second at once. Replug the first: Console stays on the second. Unplug the second and plug a third unit into the same cable: it connects at once.
32. With two units on USB and Console on the first, use "Enter bootloader mode without installing" on the first, then copy its UF2 back within 15 s. The picker shows the first unit disconnected, with the second listed, and Console reconnects to the first on any port without switching. Repeat and leave the first in bootloader mode: Console moves to the second after about 15 s, or at once if the second is picked.
33. With two units on USB and Console on the first, sleep the Mac for a minute and wake it. Console comes back on the first, never the second.

## If something looks wrong

**Read `RADIO.BLE_STATUS`.** Plug in USB data (the read is a USB request) and run this from the firmware repo:

```
cd /Users/weeblabs/DSPi
/Users/weeblabs/venv/bin/python tools/radio/ble_ctrl.py status
```

If the read fails because the device is busy or cannot be opened, quit Console and try again. The output is a list of flags and counters. The ones that matter most are listed below.

- `on`, `host`, `address`: all true while Bluetooth control is on. If `host` is false, the Bluetooth stack did not start.
- `advertising`: true when no central is connected. If it is false with `connected` also false, the unit cannot be found.
- `adv_halted`: the controller refused to advertise. Switch Bluetooth control off and on over USB to retry.
- `connected`, `notify`, `holder`: a central is attached, subscribed to replies, and holds control.
- `conns`, `disconnects`, `rejects`, `frag_drop`, `rsp_drop`: counters since boot. A rising `rejects` count means a second central was refused. A rising `frag_drop` count means the unit dropped request fragments that did not join up.

**Other checks.**

- `ble_ctrl.py scan` lists every unit advertising the control service. It needs `bleak` in that venv (`pip install bleak`). `ble_ctrl.py discover` asks the unit over Bluetooth whether it is held and in open mode. Quit Console before using these, since the unit accepts one central at a time.
- `tools/radio/radio_status.py` shows the whole radio, including Wi-Fi and Bluetooth audio.

**Reading the log.**

| Log line | What it means |
|---|---|
| `no connect, this Mac does not know the peripheral` | macOS forgot the unit's identifier. A fresh scan finds it again. |
| `connect failed` or `disconnected` | CoreBluetooth's own error, quoted. |
| `not ready after 8.0 s (discovering services)` | The connection came up but never got as far as being usable. The stage in brackets shows where it stopped. |
| `control service not found` or `control characteristics not found` | The unit is not running BLE control firmware, or the GATT database is wrong. |
| `reply subscription failed` | The reply notifications could not be switched on. |
| `DISCOVER got no answer` | Identification failed. Console retries after 120 s. |
| `control ble ...: refused, ...` | The unit answered but refused access. `tokenRejected` means this Mac's token is stale. `openModeOff` means there is no token and open mode is off. `inUse` means another client holds control. |
| `trying Bluetooth` followed by `Bluetooth did not connect (...)` | The link order reached Bluetooth, and why it gave up. |
