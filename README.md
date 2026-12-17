<h1 align="center">Battistics</h1>

<p align="center">
  A free, open-source MacBook battery monitor and Keep Awake utility for macOS.<br>
  Check the charge and control Keep Awake from your iPhone with Battistics Remote.
</p>

<p align="center">
  <a href="https://github.com/doguyilmaz/battistics/releases/latest"><b>Download for Mac</b></a> ·
  <a href="https://apps.apple.com/app/id6827062128"><b>Get Remote for iPhone</b></a> ·
  <a href="https://battistics.doguyilmaz.com">Try the menu bar demo</a> ·
  <a href="https://battistics.doguyilmaz.com/docs/">Documentation</a>
</p>

![Battistics showing Mac battery health, charge cycles and power in the menu bar alongside the Keep Awake controls on iPhone](site/public/og.png)

## Install

**Mac** · Apple Silicon, macOS 14 or later. Open the [latest DMG](https://github.com/doguyilmaz/battistics/releases/latest) and drag Battistics to Applications, or use Homebrew.

```sh
brew install --cask doguyilmaz/tap/battistics
```

Both installations receive updates in the app. The Mac app works on its own.

**iPhone** · iOS 17 or later. Install [Battistics Remote](https://apps.apple.com/app/id6827062128), sign in to iCloud with the same Apple Account on both devices, then turn on **iPhone › Show this Mac in Battistics Remote** on your Mac. You can also choose **Try a Sample Mac** on the first screen.

## Check your Mac from your iPhone

Does your download need another half hour? Add 30 minutes from the Lock Screen or stop Keep Awake when you’re done. Check the last update time to see how fresh the reading is.

<p align="center">
  <img src="site/src/assets/shots/live-activity.png" width="450" alt="Lock Screen Live Activity with the Mac battery level, remaining time, Add 30 minutes and Stop">
</p>

- Check each Mac’s battery, time left, temperature, lid position and connected accessories.
- Put a battery widget on the Home Screen or Lock Screen. Start a session with Siri, Shortcuts or Control Center.
- Get alerts for low battery, heat, unexpected session endings or a charge level you choose.

Remote connects over your local network or Bluetooth nearby and private iCloud when you’re away. Allow **Local Network** and **Bluetooth** on both devices for nearby use. Background updates depend on iOS and connectivity.

[Explore Remote](https://battistics.doguyilmaz.com/remote/) · [Setup and permissions](https://battistics.doguyilmaz.com/docs/iphone/) · [Connection details](docs/remote.md)

## Monitor battery health and power

See charge, capacity, cycles, temperature and power draw in the menu bar. Track changes over a day, week, month or year and export or import your history as CSV. On a desktop Mac you can still check accessory batteries and use Keep Awake.

<p align="center">
  <img src="docs/overview.png" width="49%" alt="MacBook battery health, capacity and cycle count">
  <img src="docs/appearance.png" width="49%" alt="Menu bar icon styles, colors and text settings">
</p>

Choose from five menu bar styles. Set alerts for low battery, charging, temperature and health. Open **Energy** to see which apps are busiest. Battistics samples app activity only while you’re looking.

[Battery readings](https://battistics.doguyilmaz.com/docs/battery/readings/) · [History](https://battistics.doguyilmaz.com/docs/battery/history/) · [Alerts](https://battistics.doguyilmaz.com/docs/battery/alerts/)

## Keep your Mac awake

Keep the display on, let it sleep while the Mac works, or keep the Mac awake with the lid closed. Pick a profile, set a timer from 15 minutes to 12 hours, or run until you turn it off.

Closed-lid mode needs a one-time power helper approval. Enable it separately for iPhone or automation. Keep the Mac ventilated. **Session Protection** can stop a session on low battery or under thermal pressure.

[Compare modes](https://battistics.doguyilmaz.com/docs/keep-awake/modes/) · [Closed-lid setup](https://battistics.doguyilmaz.com/docs/keep-awake/closed-lid/) · [Session protection](docs/session-protection.md)

### Terminal and AI clients

Turn on **Automation › Local automation**, use **Copy Terminal setup**, paste the copied line into your shell profile and open a new terminal. This command keeps your Mac awake while Swift builds your project.

```sh
battistics run --name Build -- swift build
```

The session ends when the command finishes, after 12 hours at most, or earlier if protection intervenes. Ending Keep Awake never kills the command. AI clients can use the bundled local MCP server to start and stop named sessions.

[CLI reference](docs/developer-sessions.md) · [MCP setup](docs/mcp.md)

## Privacy

Battery history stays on your Mac. iPhone sharing is off by default. When enabled, your private iCloud database establishes trust for encrypted nearby connections. Turning sharing off closes those connections and revokes the shared credential. No developer relay, analytics or tracking.

[Privacy policy](https://battistics.doguyilmaz.com/docs/privacy/) · [Nearby connection validation](docs/nearby-handoff.md) · [Device testing](docs/remote-device-validation.md)

## Build and test

```sh
brew install xcodegen
make run
make test
```

The MCP dependency requires Swift 6.1 or later. Run `make gen`, then open `Battistics.xcodeproj` in Xcode. Use the `BattisticsPhone` scheme with the `-demo` launch argument for sample Macs in the iOS Simulator.

After a debug build, run `scripts/test-cli.py`, `scripts/test-mcp-stdio.py` and `scripts/test-automation.py` (`--tour`, `--remote`) for integration checks.

The Astro and Starlight site lives in `site/`. Run `cd site && bun install && bun run dev` for local development. See [hosting and deployment](docs/hosting.md).

Both apps support English and Turkish. [Get help](https://battistics.doguyilmaz.com/docs/troubleshooting/) · [Report a problem](https://github.com/doguyilmaz/battistics/issues) · [MIT license](LICENSE)
