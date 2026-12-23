# Unsaved Preset Changes

The device decides whether the sound differs from the active preset. The app only describes what changed, and asks before an action that would lose it.

## Who knows what

- **Whether** something is unsaved comes from `STORE.SAVE_STATE` and its notification. Flag 0x0001 means a person changed the sound. Flag 0x0200 means an automation did. `DSPViewModel.followSaveState` publishes the first as `hasUnsavedChanges`.
- **What** changed is worked out by the app. `savedSnapshot` holds the last state known to match the preset, and `computeDiff()` compares the live state with it. The list can be incomplete, so it never decides whether to ask.

## The baseline

`savedSnapshot` is taken again in these cases.

- The device reports that nothing is unsaved any more, after a save or a load.
- The whole parameter block was read while nothing was unsaved.
- The whole parameter block was read after a preset load that something else started (`savedSnapshotIsStale`), even when a change followed at once.

If changes already existed when the baseline was taken, `changesPredateSnapshot` is set and the dialog says that some changes are not listed.

## When the app asks

Switching presets, copying a preset, switching devices and quitting show the Unsaved Changes dialog when a person changed the sound. An automation's changes alone do not trigger it, except for a copy, because a copy also saves them. Save Preset asks only when an automation changed the sound.

Clearing has its own confirmation. A backup refuses to start while anything is unsaved.

## Saving

`PresetActions` holds the shared actions. `savePresetUnlocked` returns once the device has run the request. The device stores its preset list before the sound, so a moved save counter is not enough and `last_result` decides.
