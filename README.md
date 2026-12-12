# SpeakersSync

**English** | [简体中文](README.zh-CN.md)

Play your Mac's sound on up to three speakers at once, and keep them in sync.

SpeakersSync is a macOS menu bar app. It takes whatever your Mac is playing and sends it to the speakers you choose: Bluetooth, USB, built-in, or a mix. Different speakers lag by different amounts, which you hear as an echo. SpeakersSync lets you delay each one so they line up.

## Features

- **Up to three speakers**, each with its own on/off switch, volume and delay. You can change them while music plays.
- **One volume for everything.** The keyboard volume and mute keys control all active speakers together.
- **Automatic calibration** (experimental). Your Mac's microphone measures each speaker, then the app suggests delay and volume settings for you to accept or discard.
- **Reconnects by itself** when a speaker drops out and comes back.
- **Works with any app's audio**, with no extra audio driver to install.
- **English and Simplified Chinese.** The app follows your system language, or you can choose one in the control panel.

## Install

You need macOS 14.2 or later and an Apple Silicon Mac (M1 or newer).

1. Download the `.dmg` file from the [latest release](https://github.com/qinwenshuo/SpeakersSync/releases/latest), open it, and drag SpeakersSync to Applications.
2. Open the app. macOS will say it can't verify the app, because it isn't notarized by Apple. Click **Done**, then go to **System Settings → Privacy & Security** and click **Open Anyway**.
3. Allow system audio recording when asked. The app needs this to pass the sound on to your speakers. You may have to reopen the app afterwards.

### Build from source

You need Xcode, or the Command Line Tools with Swift 5.9 or later. Intel Macs may work this way, but haven't been tested.

```bash
git clone https://github.com/qinwenshuo/SpeakersSync.git
cd SpeakersSync
./build-app.sh
cp -R build/SpeakersSync.app /Applications/
open /Applications/SpeakersSync.app
```

## Use

1. Connect your speakers to the Mac.
2. Click the speaker icon in the menu bar and choose **Open Control Panel**.
3. Pick a device for Speaker A, B and C. One or two is fine too.
4. Play something. Set the overall level with your volume keys, and balance the speakers with each one's own **Volume** slider.

Closing the window leaves the app running in the menu bar. To go back to normal playback, choose **Quit and Restore Normal Playback**.

### Getting the speakers in sync

**By ear:** click **Test Click**. Whichever speaker you hear first needs more **Delay**. Adjust until the clicks merge into one.

**Automatically:** put your Mac where you normally listen, keep the room quiet, and click **Calibrate**. Each speaker plays a few short test sounds, which takes about 20–35 seconds. Nothing changes until you click **Apply**.

Bluetooth delay can change between connections, so you may need to adjust again after reconnecting.

## Troubleshooting

- **No sound:** check that SpeakersSync is allowed to record system audio in System Settings → Privacy & Security, then reopen the app.
- **The app asks you to change the output:** in System Settings → Sound, choose a regular speaker rather than a virtual or multi-output device.
- **One speaker stays too quiet:** some speakers have their own volume, separate from the Mac's. Turn it up on the speaker itself.

## Privacy

All audio is processed on your Mac. Nothing is saved or uploaded. The microphone is used only during calibration.

## How it works

SpeakersSync captures system audio with a Core Audio process tap and keeps it in a short shared buffer. Each speaker reads from that buffer at its own delay, with small speed corrections because every device's clock runs slightly differently. This adds at least 100 ms of delay overall, so video may look slightly ahead of the sound.

The audio engine is in `Sources/DSP`, the calibration analysis in `Sources/CalibrationCore`, and the SwiftUI app in `Sources/SpeakersSync`.

To run the tests:

```bash
./test-dsp.sh
./test-routing.sh
./test-calibration.sh
```

## License

[MIT](LICENSE)
