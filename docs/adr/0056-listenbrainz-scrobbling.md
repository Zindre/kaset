# ADR-0056: ListenBrainz scrobbling and per-service delivery

## Status

Accepted

## Context

[ADR-0011](0011-scrobbling-support.md) introduced scrobbling with Last.fm as the only service and named ListenBrainz as the next one. Two things stood in the way of a second service:

1. **Authentication** — ListenBrainz has no browser authorization flow for desktop clients. Each user has a personal user token, shown on [listenbrainz.org/settings](https://listenbrainz.org/settings/), that is sent as `Authorization: Token <token>`. There is no shared secret, so no proxy worker is needed.
2. **Delivery** — `ScrobbleQueue.flush(to:)` removed a track as soon as any service accepted it. With two services, a play that reached one service while the other was offline was lost for the other.

## Decision

### ListenBrainz service

`ListenBrainzService` conforms to `ScrobbleServiceProtocol` and talks to `https://api.listenbrainz.org` directly:

- `GET /1/validate-token` checks a pasted token and returns the user name. The token and user name are stored in the Keychain through `KeychainCredentialStore`, like the Last.fm session key.
- `POST /1/submit-listens` sends `playing_now` for now playing (without `listened_at`), `single` for one scrobble and `import` for a batch.
- Each listen carries `artist_name`, `track_name`, `release_name` when known, and `additional_info` with `duration_ms`, `submission_client`/`media_player` (`Kaset`) and their versions, `music_service` (`music.youtube.com`) and an `origin_url` built from the video ID.
- Requests send a `User-Agent` of the form `Kaset/<version> ( https://github.com/sozercan/kaset )`, as the API asks.
- Status codes map to `ScrobbleError`: 401/403 to `invalidCredentials`, 429 to `rateLimited`, 5xx to `serviceUnavailable`. A 401 on a submission means the token was revoked or reset, so the service forgets the stored token and moves to an error state, and Settings asks for a new one. Plays owed to ListenBrainz stay queued for the next connection.
- Listens the API would refuse (empty artist or title, or a timestamp before `1033430400`) are rejected locally. A 400 for a whole batch is retried one listen at a time, one second apart to respect the one-request-per-second guidance, so a single bad listen cannot hold back the rest. Both kinds of rejection are final: the result is marked not `retryable`, and the queue stops offering that listen to ListenBrainz. If a request in the fallback fails for another reason, or the user disconnects meanwhile, the whole batch is retried on the next flush; ListenBrainz deduplicates listens with the same timestamp and track.

### Token services in Settings

`TokenScrobbleServiceProtocol` refines `ScrobbleServiceProtocol` with `connect(token:)` and the URL of the page that shows the token. `ScrobbleServiceRow` shows a secure token field, a link to that page and a Connect button for such services, and keeps the existing browser flow for Last.fm. `authenticate()` on a token service opens the token page.

### Per-service delivery

Each queue entry records the services it is still owed to (`pendingServices`), set to the enabled and connected services when the play is enqueued. A flush sends each service a batch of up to 50 of its own pending tracks and removes only that service from the entries it accepted; an entry leaves the queue once no service is left, or when it is older than 14 days. A failed track, or one rejected with a retryable result (such as Last.fm's ignored scrobbles), stays pending for that service only, as before; a result marked not `retryable` settles the track for that service like an acceptance. Entries owed only to a disabled or disconnected service stay until they expire, and the coordinator schedules flushes only while an eligible service has something pending.

The queue keeps its file, `scrobble-queue.json`. Entries are written as the track's own fields plus a `pendingServices` array, so builds from before this change can still parse the file. A downgrade is not lossless, though: an older build sends every entry to Last.fm, including ones Last.fm already accepted or ones owed only to ListenBrainz, and rewrites the file without `pendingServices`. Entries without `pendingServices` were written when Last.fm was the only service and are migrated as owed to Last.fm.

## Consequences

### Positive
- Kaset can scrobble to ListenBrainz alone or alongside Last.fm, with no new infrastructure.
- A play reaches every service it was queued for, whichever service is offline.
- The queue file stays parseable by older builds, although a downgrade can re-send queued entries to Last.fm.

### Negative
- Users copy a token by hand instead of approving access in the browser.
- Services are identified in the queue by `serviceName`, so renaming a service orphans its pending entries until they expire.

## References

- [ListenBrainz API: core endpoints](https://listenbrainz.readthedocs.io/en/latest/users/api/core.html)
- [ListenBrainz JSON documentation](https://listenbrainz.readthedocs.io/en/latest/users/json.html)
