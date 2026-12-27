# Settings and SIP-off mode

## What works when

| | SIP on | SIP-off mode |
|---|---|---|
| Receive messages, reactions and voice messages | yes | yes |
| Send texts and files | yes | yes |
| Typing and read receipts | through the screen | yes |
| Reactions | through the screen | the six standard ones try the helper, then the screen |
| Location | through the screen, less reliable | yes |
| Link cards | no | yes |
| Name and photo | contacts only | contacts, or everyone who writes |
| Location spoofing | yes | yes |

"Through the screen" means Zazu clicks in Messages and Maps. That needs an unlocked Mac, `contacts` turned on and the system language set to English.

## Settings

Settings are in `~/Library/Application Support/Zazu/config.json`. Run `./zazu start` again after a change.

| Setting | Default | |
|---|---|---|
| `server` | `http://127.0.0.1:8787` | your server, https unless it's on this Mac |
| `allow` | `[]` | who Zazu listens to, like `["+15555550101"]`. Empty means everyone |
| `dryRun` | `false` | receive, but never send |
| `readReceipts`, `typing` | `true` | mark a message as read and show typing as soon as it arrives. Send a `typing` job with `on: false` if you won't answer |
| `contacts` | `false` | save a "Zazu ABC234" contact for each person who writes. See [name and photo](#name-and-photo) |
| `voice` | `false` | turn voice messages into text on the Mac. Run `./zazu allow-voice` first |
| `helper` | `false` | turn on [SIP-off mode](#sip-off-mode) |
| `location` | `false` | read and ask for locations |
| `phoneLocation` | `false` | let your server set the location of your own iPhone |
| `linkCards` | `false` | show a title card for a link. The Mac opens the page to get it |
| `shareName` | `false` | send the account's name and photo to everyone who writes. Needs SIP-off mode |

## SIP-off mode

This loads a small helper into Messages.

1. Start the Mac in [recovery mode](https://support.apple.com/102518), open Terminal there, run `csrutil disable` and restart.
2. Let Messages load it:

   ```sh
   sudo defaults write /Library/Preferences/com.apple.security.libraryvalidation DisableLibraryValidation -bool true
   ```

3. Set `helper` to `true`, and `location` if you want it, then run `./zazu start`. Zazu restarts Messages when nobody has touched the Mac for 30 seconds.

While the helper is loaded, any program running as the same user can use it, including to read shared locations. It stays loaded until Messages quits.

To undo it, run `./zazu stop`, `sudo defaults delete /Library/Preferences/com.apple.security.libraryvalidation DisableLibraryValidation`, and `csrutil enable` in recovery mode.

## Name and photo

To show your bot's name and picture only to people it talks to:

1. In Messages > Settings > General, set up name and photo sharing and choose to share automatically with **Contacts Only**.
2. Set `contacts` to `true`. Zazu saves each person before it answers, so Messages can share the name and photo with them.

## Location spoofing

This makes your own iPhone report a place you choose. It uses [pymobiledevice3](https://github.com/doronz88/pymobiledevice3), which you install separately.

1. Install the tool. `pipx` comes from [Homebrew](https://brew.sh):

   ```sh
   brew install pipx
   pipx install pymobiledevice3
   ```

2. Plug one iPhone (iOS 17 or later) into the Mac and tap Trust. Then show the Developer Mode switch, and turn it on in Settings > Privacy & Security:

   ```sh
   ~/.local/bin/pymobiledevice3 amfi reveal-developer-mode
   ```

3. Turn on spoofing and pick a place:

   ```sh
   ./zazu phone on
   ./zazu phone 40.690008 -74.045843
   ```

`./zazu phone clear` goes back to the real location, and `./zazu phone off` turns it off. The place holds while the phone stays plugged in, and is set again after you replug it or log back in. To let your server choose the place, set `phoneLocation` to `true`.

## Updating

```sh
git pull
./zazu install
./zazu start
```

Each build gets a new signature, so macOS asks for the permissions and token again. Set `ZAZU_SIGN_IDENTITY` to a signing certificate to keep them.
