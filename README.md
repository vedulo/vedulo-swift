# Vedulo for iOS

See what people do in your app, where they came from and what brings in money, next to your website and your server in one place.

- **Only what you send.** Vedulo never reads the screen, views, text fields or touches, and never uses the advertising id (IDFA). Nothing to ask permission for under App Tracking Transparency. It ships a privacy manifest.
- **Nothing lost offline.** Events wait in a queue on the device, survive restarts, and go when the phone is back online or the app goes to the background.
- **Counted once.** A batch that fails is sent again unchanged, with the same event ids, so the server never counts it twice. It backs off when the server is busy.
- **Light.** No dependencies, one small queue on disk, batches of up to 500 events.
- **Same person everywhere.** `identify` joins what this device did before sign-in to the user, and your server's events to both.

iOS 14 and later (also tvOS 14 and macOS 11).

## Install

**Swift Package Manager.** In Xcode: File → Add Package Dependencies, then `https://github.com/vedulo/vedulo-swift`. Or in `Package.swift`:

```swift
.package(url: "https://github.com/vedulo/vedulo-swift", from: "0.1.0")
```

**CocoaPods.**

```ruby
pod 'Vedulo', '~> 0.1'
```

## Quick start

Use the project's **public key** (`vd_pub_...`, in Settings → Install). It can only add events, so it is safe in an app.

```swift
import Vedulo

// Once, at start (for example in your App's init or application(_:didFinishLaunchingWithOptions:)).
var config = Vedulo.Configuration(key: "vd_pub_...", host: URL(string: "https://vedulo.com")!)
config.trackLifecycle = true // optional: app_installed, app_updated, app_opened, app_backgrounded
Vedulo.setup(config)

// Then anywhere.
Vedulo.shared?.screen("Home")
Vedulo.shared?.track("project_created", properties: ["template": "blank"])
```

A screen is a name you choose: Vedulo never looks at what is on it. Events after `screen` carry its name, as events on a web page carry the page.

## Who it is: identify, group, reset

```swift
// On sign-in. Everything this device did before joins this user. Traits describe the person.
Vedulo.shared?.identify("user-123", traits: ["plan": "pro", "role": "admin"])

// The account they work in (a company, a team).
Vedulo.shared?.group("acme", traits: ["name": "Acme", "seats": 12])

// On sign-out, so the next person on this phone starts fresh.
Vedulo.shared?.reset()
```

Use your own stable user id, not an email address. To join your server's events to this device, send it `Vedulo.shared?.anonymousID` with sign-up.

## Revenue

**Send purchases from your server when you can.** Your server knows a payment really happened (after App Store Server Notifications or your payment provider confirms it), it sees refunds, and nobody can forge it. Use a server SDK (Node, Python, Go, Ruby, PHP) with the secret key and the same user id:

```python
vedulo.track("user-123", "subscription_started", {"plan": "pro", "currency": "EUR"}, revenue=49)
```

When there is no server, the app can send what it was told by StoreKit. The public key only takes money coming in, never refunds:

```swift
Vedulo.shared?.track("coins_bought", properties: ["pack": "coins_100", "currency": "EUR"], revenue: 4.99)
```

## Lifecycle events (opt-in)

With `trackLifecycle = true`:

| Event | When | Properties |
|---|---|---|
| `app_installed` | the first start on this device | `version` |
| `app_updated` | the first start of a new version | `version`, `previous_version` |
| `app_opened` | each start and each return from the background | `version`, `from_background` |
| `app_backgrounded` | the app left the screen | |

Whether or not they are on, the queue is sent when the app goes to the background and when the network comes back.

## Privacy

- Sent with every event: the app's version, the OS and its version, phone or tablet, and the preferred language. No device model, no advertising id. Like any request, it reaches the server from the phone's network address; the project's settings say what is kept of it.
- `optOut()` drops what waits and sends nothing more, across restarts, until `optIn()`.
- Kept on the device, in Application Support and out of backups: `vedulo_anon`, `vedulo_user`, `vedulo_group`, `vedulo_queue` (at most 1000 events, oldest dropped first), `vedulo_version`, `vedulo_opt_out`.

## Options

| `Vedulo.Configuration` | Default | |
|---|---|---|
| `flushAt` | 20 | send as soon as this many wait |
| `flushInterval` | 5 s | otherwise send this long after the first |
| `maxQueue` | 1000 | most events kept on the device |
| `appVersion` | from the bundle | |
| `trackLifecycle` | false | |

`flush(completion:)` sends now.

## Develop

```sh
swift test   # unit tests and the contract test against a local mock server
```

The contract every mobile SDK meets is `sdk/contract/mobile.json` in the Vedulo repository (copied to `Tests/VeduloTests/Resources`).
