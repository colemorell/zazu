# Zazu

Your own texting line on iMessage. Zazu runs on a spare Mac and lets your app or AI agent text with people: read messages, reply, react, show typing, and see someone's location when they share it.

You write the bot, and Zazu handles iMessage. It can also set the location your own iPhone reports.

I'm [Cole Morell](https://github.com/colemorell). I had an extra Mac mini lying around, bought a used iPhone mini on Facebook Marketplace for about $100 in an In-N-Out parking lot, and built this in about 7 days. One or two of those were solid building. The rest was fixing location and reactions.

## Things to know going in

This is an experiment, but it works, and it's a good fit for running your own texting agent. Companies already do this at a much larger scale. If you want to build a whole business on it, be ready to buy a lot of hardware and to keep resetting or replacing Apple accounts.

- **Keep it to about 50 new contacts a day.** Your Apple account can get flagged or blocked from iMessage, and texting a lot of new people makes that more likely.
- **Set your own safeguards.** Zazu doesn't limit how many people you text or how often. Decide who your bot can talk to, how much it sends and how people can stop it. The [`allow` setting](docs/setup.md#settings) limits it to people you list.
- **It needs System Integrity Protection (SIP) turned off** for typing, read receipts and location to work well. That makes the whole Mac less secure.
- **It uses undocumented Apple functions**, loaded into the Messages app, so any macOS update can break it.

Use a spare Mac and a spare Apple account, with nothing on them you'd mind losing.

## Location and consent

Location is off by default. When you turn it on, Zazu only reads people who chose to share their location with that Apple account, and checks again on each read. When they stop sharing, reads stop. It also passes on a location pin someone sends in a message.

Sharing with an account isn't the same as agreeing to have software read it. Tell people that a program reads their messages and location, what you do with both, and how to stop. Only keep what you need.

[Location spoofing](docs/setup.md#location-spoofing) is off by default too. It only works on an iPhone plugged into your Mac. Everyone the phone shares its location with sees the made-up place, so don't use it to mislead people.

## Demo

With the example server running, text the Mac's account from another phone:

| You text | You get |
|---|---|
| `zazu hello` | "You said: hello" |
| `zazu love` | a heart on your message |
| `zazu share` | a request to share your location |
| `zazu where am i` | your address, if you share your location |

`zazu hello` works right away. The others need [SIP-off mode](docs/setup.md#sip-off-mode), or `contacts` on and an unlocked screen, and the last two need `location` on. The example only answers messages that start with "zazu".

To write your own server, see [docs/protocol.md](docs/protocol.md).

## Hardware

- A Mac mini with an Intel chip. SIP-off mode has only run on that. The Apple silicon version builds, but nobody has run it inside Messages yet.
- A used iPhone mini, so the account has a phone number. You can use an email address without one.

You need macOS 13 or later and Xcode or its Command Line Tools (`xcode-select --install`).

## Setup

1. On the spare Mac, sign in to Messages with the spare Apple account and leave Messages open.

2. Build and install:

   ```sh
   git clone https://github.com/colemorell/zazu.git
   cd zazu
   ./zazu install
   ```

3. In System Settings > Privacy & Security, add `/Applications/Zazu.app` to **Full Disk Access** and **Accessibility**.

4. Make a token, then start the example server with it. It runs until you stop it, so open a second Terminal window for the next steps.

   ```sh
   export ZAZU_TOKEN=$(./zazu new-token)
   python3 examples/echo_server.py
   ```

5. Check the setup and start:

   ```sh
   ./zazu doctor
   ./zazu start
   ./zazu log
   ```

   macOS asks to let Zazu control Messages the first time it sends. Allow it.

That gives you incoming messages and replies. [docs/setup.md](docs/setup.md) covers the settings, SIP-off mode, location, name and photo sharing, and location spoofing.

## Tests

```sh
python3 tests/test_agent.py
```

They use a made-up message database and a stand-in for the iPhone, and send nothing. They don't cover SIP-off mode, real sending, reading a real location or a real iPhone.

## License

[MIT](LICENSE). Credits for other people's code are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

iMessage, Messages, Find My and macOS are trademarks of Apple Inc.
