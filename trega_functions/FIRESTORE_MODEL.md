# Trega Firestore Data Model

Project: `tregaxmuse`. Status enums use **lowercase** strings to match the
admin panel (`~/workspace/trega/trega_admin/`). There is **no chat** collection
by design, negotiation happens through structured bids/offers.

## Collections

### `users/{uid}` (uid = Firebase Auth uid)
| Field | Type | Notes |
|---|---|---|
| phone | string | E.164, from Firebase phone auth (new accounts store the full `+91...` or other-country form; older Indian accounts may hold bare 10 digits, which the server normalizes to the same E.164 identity, see `normalizePhone` in `safety.ts`) |
| name | string | display name |
| email | string? | optional, collected at profile setup (skippable there) and editable later in Profile, Settings, Edit profile; stored trimmed and lowercased; absent, null or empty string all mean no email on file. Used only for transactional mail (order updates and receipts) sent from `orders@trega.in`; never required to buy or sell. Client-writable through the user update allow-list in `firestore.rules` |
| avatarUrl | string? | Storage URL |
| role | string | `buyer` \| `seller` \| `admin` |
| verifiedSeller | boolean | admin-verified seller badge (set by `setUserKycStatus`) |
| kycStatus | string | `unverified` \| `pending` \| `verified` \| `rejected` (server/admin-managed) |
| kycNote | string? | admin note set on manual verify/reject via `setUserKycStatus` (shown in the admin panel) |
| kycName | string? | from Aadhaar (on verified) |
| kycAgeVerified | boolean? | true when Aadhaar verification proved the seller is 18 or older; the date of birth itself is never stored (legacy `kycDob` values are deleted by re-verification and by the one-time `cleanupLegacyKycFields` admin callable) |
| ratingAvg | number | server-written average of visible ratings, 0 when none; maintained by `submitRating` / `hideRating` |
| ratingCount | number | server-written count of visible ratings |
| completedSales | number | server-written count of delivered sales; incremented by `confirmDelivery` and backfilled from orders by the publish checks when missing or stale |
| completedPurchases | number | server-written count of delivered purchases, same maintenance as completedSales |
| banned | boolean? | server/admin only; true blocks selling, bidding, accepting and KYC (see `bannedIdentities`) |
| bannedAt / banReason | timestamp? / string? | set by `banUser`; kept as history after an unban |
| unbannedAt / unbannedBy | timestamp? / string? | set by `unbanUser` |
| referralCode | string? | server-generated unique 8-char invite code, claimed lazily by `getReferralInfo` against `referralCodes/{code}`; never client-writable |
| referredBy | string? | referrer uid, server-written once by `attributeReferral` inside the first 7 days; never changeable |
| referredAt | timestamp? | when attribution landed |
| referralRewardsEarned | number? | server-written count of Rs 100 referrer rewards earned; incremented in the same transaction that creates a referrer payout and capped by `flags.referralRewardCap` (default 10) |
| blockedCount | number? | server-written count of users this account blocked; maintained by `blockUser` / `unblockUser` for admin visibility, never client-writable |
| blockedByCount | number? | server-written count of accounts that blocked this one; same maintenance as `blockedCount`. The app never shows it to the blocked user |
| fcmTokens | string[]? | device push tokens, client-written via `saveFcmToken`; dead tokens are pruned server-side after FCM rejects them |
| fcmTokenUpdatedAt | timestamp? | last token save |
| settings.pushTransactional | boolean? | "Order and offer updates" push choice (bids, offers, orders, delivery, other activity); default true; the legacy `settings.notifications` key is read as this choice when absent and kept in sync by the app |
| settings.pushMarketing | boolean? | "Offers and promotions" push choice; one unified permission grant turns both choices on together (app writes true on grant); absent means never set, and `sendCampaign` treats absent-with-live-token as on; explicit false always excluded |
| createdAt | timestamp | |

Push consent is enforced server-side on every send:
`onNotificationCreate` skips the tray push when
`pushTransactional` is off (the inbox doc still stands), and
`sendCampaign` skips users without the marketing opt-in,
counting them as `skippedNoConsent` on the `campaigns` doc.
The client update allow-list already covers the whole
`settings` map, so no rules change is needed for these keys.

The client update allow-list in `firestore.rules` is unchanged, so
none of the aggregate or ban fields above are client-writable, and
user creation rejects them outright.

### `users/{uid}/private/{docId}`, owner-only private data

| Field | Type | Notes |
|---|---|---|
| (payout doc) upiId | string | seller's payout UPI ID (`docId: 'payout'`) |
| (address doc) kind | string | always `'address'` (`docId: 'address_<pushId>'`) |
| (address doc) label | string | optional label, e.g. "Home" |
| (address doc) line1/line2/city/state/pincode | string | structured pickup address |
| (address doc) createdAt | string | ISO-8601 |

Rules: only the owning user (and admins) may read; only the owner may
write. Buyers never see this, pickup addresses are copied per-listing into
`listings/{id}/private/details` (which also snapshots the `payoutUpi` used
at publish time, so payouts stay correct even if the seller changes it
later). The sell flow auto-saves new pickup addresses here (deduped) and
prefills the payout UPI field from the saved value; Profile → Settings
manages both. Checkout reuses the same collection for the buyer's delivery
address (one-tap picker + auto-save on order creation, deduped), manual
entry always stays available on both flows.

Client-only notes (no schema change, 2026-10-24): the sell flow keeps a
local draft in SharedPreferences (`sell_draft_v1`: step, category,
fields, payout UPI, camera photo paths that still exist) and restores it
when the seller returns; it is cleared on publish or discard. PIN →
city/state autofill uses the free India Post API
(`api.postalpincode.in/pincode/<pin>`, no key) on both sell and checkout
forms; a failed lookup leaves both fields manually editable. Offer cards
show counterparty names by reading the public `users/{uid}` profile
client-side (bid docs carry ids only); the listing seller card shows
`avatarUrl` when set.

### `users/{uid}/blocked/{blockedUid}`, block list (Guideline 1.2)

| Field | Type | Notes |
|---|---|---|
| blockedUid | string | the blocked user's uid, same as the doc ID; stored so collection group reads never parse paths |
| blockedAt | timestamp | server-set at block time |

Doc ID is the blocked user's uid, so one block per pair per
direction. The owner reads their own list (the app hides blocked
sellers' listings from feeds, search, category pages, wishlist,
and recently viewed, and shows a blocked state with an unblock
action on the listing page). Admins may read for support. Writes
go only through the `blockUser` / `unblockUser` callables
(`firestore.rules` denies direct client writes), because blocking
must also reject open bids between the pair and maintain
`blockedCount` / `blockedByCount` on both user docs in one
transaction. Nobody can read another user's block list, and the
blocked user is never notified: `placeBid` and `acceptBid` refuse
with one neutral message ("This offer cannot be placed.") that
does not reveal who blocked whom, and auto-rejected bids carry no
block marker. Blocking ends open offers between the pair at block
time; accepted offers and orders complete normally, and ratings
still follow completed orders (refusing them would let a seller
dodge an honest rating by blocking after delivery; rating text
passes the content filter and ratings can be reported and
hidden). Account deletion removes the user's own blocks, blocks
other users hold against them, and the matching counter changes.
Rate tier `blocks` (30/hour).

### `categories/{id}`
| Field | Type | Notes |
|---|---|---|
| name | string | e.g. "Gaming" |
| slug | string | e.g. "gaming" |
| icon | string? | icon name / URL |
| active | boolean | |
| sortOrder | number | |

Seed: Gaming, Mobiles, Laptops, Cameras, Music, Fashion, Furniture, Home Appliances, Cycles, Watches, Collectibles, Books, Others.

### `config/app`

Single doc. Public read, console-only write (see `firestore.rules`).
Strict force-update gate, one minimum build number per platform. No
Cloud Function is involved, and no rules change is needed, the existing
public `config/{docId}` read already covers this doc (only
`config/rateLimits` is excluded from it). The app's bundled default is
unenforced.

| Field | Type | Notes |
|---|---|---|
| minAndroidBuild | number | integer, minimum Android build number, `0` or absent means unenforced |
| minIosBuild | number | integer, minimum iOS build number, `0` or absent means unenforced |
| flags | map? | feature flags for rollback, see below |

Feature flags (`flags` map, added 2026-12-19). Every flag has a
bundled default that applies when the doc, the map or the key is
absent, on both the server (`readFeatureFlags` in `safety.ts`, one
doc get per handler run) and the app, so a missing config can never
silently disable a safety check. Console writes only, like the rest
of `config/app`.

| Flag | Default | Effect |
|---|---|---|
| videoRequired | true | when true, a new listing without a video is routed to admin review with the `missing_video` flag; when false, listings may go live without a video (the app also stops requiring one) |
| savedSearchAlerts | true | when false, the saved-search match trigger is a no-op (saved searches still save, nobody is notified) |
| ratingsEnabled | true | when false, `submitRating` refuses new ratings and the app hides rating prompts; existing ratings stay readable |
| referralProgram | true | when false, referral codes still attribute but the reward sweep creates no new payouts |
| referralRewardCap | 10 | maximum Rs 100 rewards one referrer can earn (so at most Rs 1,000 at the default). Numeric flag, read by `readFeatureFlags`; the invitee side is never capped by it |

Enforcement is per platform. At launch (splash flow) the app reads this
doc and compares the installed build number (integer, from
`package_info_plus`) against the minimum for its platform. An installed
build below the minimum is blocked on a non-dismissible update-required
screen. Version names are never compared, build numbers only. An absent
doc, an absent field, or `0` means unenforced for that platform.

Fail open: a fetch error, timeout, unparseable build number, or missing
doc or field means the app proceeds normally and re-checks on the next
launch. A transient failure never locks users out.

**Operational rule:** raise a minimum ONLY after the target build is
live where users get it, the Play Store for Android, the sideload
distribution channel for iOS. Raising it earlier leaves users on a
dead-end update screen with no newer build to install. Only builds
containing the check can be forced, so enforcement bites from the
release AFTER the one that ships the check.

Update targets: Android opens
`https://play.google.com/store/apps/details?id=com.trega.trega`. iOS has
no store link, the app is sideloaded with no App Store entry, so the
iOS screen is message-only plus a re-check.

### `config/delivery`

Single doc. Public read, console-only write (see `firestore.rules`).
Overrides the app's bundled Trega Express defaults, add a city here and
the app picks it up without a release.

| Field | Type | Notes |
|---|---|---|
| enabled | bool | master kill-switch |
| expressCities | string[] | city names, e.g. `["Mumbai", "Bengaluru"]` (matched case-insensitively) |
| cutoffHour | number | 24h local hour; order before → delivery tomorrow, after → day after tomorrow |

### `config/fees`

Single doc. Public read, console-only write (see `firestore.rules`).
The single source of truth for marketplace pricing, the server
(`createCashfreeOrder`) recomputes every fee from this; the app mirrors it
for display only via `FeeConfig`.

| Field | Type | Notes |
|---|---|---|
| promoActive | bool | `true` during the Zero Fee Launch, marketing flag for banners |
| sellerPct | number | seller commission %, `0` launch month, `3` standard |
| buyerPct | number | buyer protection fee %, `0` launch month, `5` standard |
| deliveryFlat | number | fixed delivery fee in INR, `99`, split 50-50 buyer/seller |
| gstPct | number | GST % on the platform fees, `18` |

Launch month: `promoActive: true, sellerPct: 0, buyerPct: 0`, only the
fixed delivery fee is charged. Month 2: flip to `sellerPct: 3`,
`buyerPct: 5` (keep `promoActive: false`) from the console, no app
update, no function deploy. TDS u/s 194O (1% of the gross sale amount)
always applies on the seller side regardless of these values.

### `config/rateLimits`

Single doc. **Server-only** (clients cannot read it, excluded from the
public `config/{docId}` read in `firestore.rules`; functions read it via
the Admin SDK). Live-overridable rate-limit thresholds per tier; any
missing/invalid tier falls back to the bundled defaults in
`trega_functions/src/rateLimit.ts`.

| Field | Type | Notes |
|---|---|---|
| `<tier>` | map | `{ limit, windowSec, blockBaseSec, blockMaxSec }` per tier |

Tiers: `kycOtp` (5/hr per account+IP), `kycVerify` (10/10min),
`bootstrap` (5/hr), `webhook` (120/hr per IP), `adminOps` (120/hr),
`bids` (60/hr), `payments` (30/hr), `deleteAccount` (3/day),
`views` (300/hr), `listingDelete` (10/hr), `shipmentRetry` (20/hr),
`disputes` (10/hr), `parcelInfo` (20/hr), `ratings` (20/hr),
`deliveryConfirm` (30/hr), `savedSearches` (30/hr),
`listingEdit` (30/hr).
Exceeding a limit blocks with exponential backoff
(`blockBaseSec * 2^(violations-1)`, capped at `blockMaxSec`); a clean
window resets the violation count, so backoff never becomes a lockout.

### `rateLimits/{tier:uid:uid | tier:ip:ip}`

Server-side rate-limit counters. Functions-only (`allow read, write: if
false` for clients).

| Field | Type | Notes |
|---|---|---|
| count | number | requests in the current window |
| windowStart | number | window start (ms epoch) |
| violations | number | consecutive over-limit hits (drives backoff) |
| blockedUntil | number | ms epoch until which requests are rejected |

### `listings/{id}`
| Field | Type | Notes |
|---|---|---|
| sellerId | string | users/{uid} |
| title | string | |
| description | string | 40 to 1000 chars, enforced in firestore.rules on create and on owner update when changed; the sell flow also enforces it at publish |
| specs | map<string, string>? | Category answers from the sell flow question step, keyed by question label (e.g. Storage, RAM). Shown as the Specifications table on the listing detail screen. Absent on listings published before this shipped and on listings where the seller skipped every question. |
| categoryId | string | categories/{id} |
| price | number | INR |
| condition | string | `brand_new` \| `like_new` \| `good` \| `fair` |
| photos | string[] | Storage URLs |
| videoUrl | string? | Storage URL of the listing video; mandatory for new listings while `flags.videoRequired` is on (checked server-side, see publish checks below) |
| videoPosterUrl | string? | Storage URL of the video poster frame |
| videoDurationSec | number? | video length in seconds, client-reported |
| photoHashes | string[]? | one 64-bit dHash per photo as 16-char hex, computed client-side at publish; the server compares them for duplicate detection |
| reviewFlags | string[]? | server-written only. Values: `duplicate_photo`, `duplicate_serial`, `new_seller_high_value`, `price_below_market`, `missing_video`, `content_filter`, `location_unverified`. All but `location_unverified` route the listing to `pending` |
| reviewFlagDetails | map? | server-written detail per flag, e.g. `{duplicate_photo: {matchedListingId, distance}, price_below_market: {median, sampleSize, price}, content_filter: {categories, fields, matchCount}}`. The content filter detail carries categories, fields, and counts only, never matched text |
| checksDoneAt | timestamp? | server-written when the publish safety checks ran; guards them to exactly one run |
| serialMasked | string? | last 4 chars of the serial as `....1234`; the full serial lives only in `private/details` |
| pickupLatApprox / pickupLngApprox | number? | pickup coordinates rounded to 2 decimal places (about a 1 km grid) for public distance buckets |
| locationVerified | boolean? | true when the pickup point came from a GPS fix, false for manual entry |
| previousPrice | number? | price before the last `editListingPrice`, for price-drop display |
| priceUpdatedAt | timestamp? | server-set on price edit |
| rankScore | number? | server-computed search relevance score, 0 to 100; see the formula below. Absent on listings published before commit 2 until a price edit or a seller rating recomputes it |
| rankScoreAt | timestamp? | when `rankScore` was last computed |
| status | string | `draft` → `live` → `sold` → `archived` (48h after payment), `pending` (publish checks, a content recheck after a text edit, or an admin hold routed it to review), or `rejected` |
| rejectionReason | string? | set when flagged/rejected |
| acceptedBidId | string? | bids/{id} once seller accepts an offer |
| soldTo | string? | buyer uid, set when payment succeeds; gates who may still read the listing after it archives |
| viewCount | number | IG-style counter: incremented ONLY by the `recordListingView` callable (3s detail-screen dwell, seller self-views never count, 1h per-viewer cooldown). Clients cannot write it (see `firestore.rules`). |
| liveAt / soldAt | timestamp? | lifecycle markers; `soldAt` starts the 48h clock to `archived` |
| createdAt | timestamp | |
| city | string | denormalized from the seller's pickup address at publish time; drives Trega Express eligibility |
| weightKg | number? | packed parcel weight in kg, legacy: captured in the sell flow only by the build that shipped parcel capture; the sell flow no longer asks, new listings carry no parcel fields, and the shipment backend reads the order's parcel fields first |
| lengthCm / breadthCm / heightCm | number? | packed box dimensions in cm, same legacy capture; caps 0.1 to 50 kg and 1 to 200 cm per side, enforced by the after-sale parcel prompt and clamped server-side |

Publish sequence (verified against the app): the sell flow creates
the draft first with an empty `photos` array, because Storage rules
need the listing to exist before media can upload under
`listingMedia/{listingId}/`. Media URLs, hashes and video fields
land in a later update, and `private/details` is written in parallel
with that update. The publish safety checks therefore cannot run at
create time:

- `onListingCreate` does the fast rejects that need no media (price
  floor, banned seller) and runs the checks at once only if the
  create payload already carries media.
- `onListingUpdate` runs the checks when a draft first has photos
  plus a video or photo hashes attached.
- `onListingPrivateDetailsWrite` re-attempts the checks when the
  private doc lands second (subcollection writes never fire the
  parent trigger), and rechecks a serial added after the checks ran.
- `sweepStaleDrafts` (hourly) force-checks drafts older than 30
  minutes that have photos but no checks (older app builds, or a
  publish interrupted after the media step).

The checks (`runListingChecks` in `safety.ts`, guarded by
`checksDoneAt` so they run exactly once) write `reviewFlags` /
`reviewFlagDetails` and flip the draft: `rejected` for a banned
seller, a price below the floor, or a new seller (no completed
sales) who already holds 3 live or pending listings; `pending`
when any routing flag fires (`missing_video` while
`flags.videoRequired` is on, `new_seller_high_value` for a new
seller above Rs 20,000, `duplicate_photo` at Hamming distance 6 or
less against another seller's live or pending listing in the newest
500, `duplicate_serial` via `serialIndex`, `price_below_market`
below 0.3 of the category median with at least 8 samples,
`content_filter` when the seller written text matches the
server-side content filter); `live`
otherwise. `location_unverified` (pickup point not from GPS) is an
admin visibility flag and never routes alone. The admin inbox
notification reflects the outcome and the flags, and the seller is
notified when a listing lands in pending or rejected. Going live
(through the checks or an admin approval) refreshes
`categoryStats` and notifies matching saved searches.

Content filter (`contentFilter.ts`, Guideline 1.2): the publish
checks scan the title, description, and spec values for
profanity (English and common Hinglish transliterations),
prohibited items (weapons, drugs, tobacco and vape, alcohol,
counterfeit bait), contact details (Indian mobile numbers, UPI
ids, email addresses, links, chat handles), and off-platform
payment bait. A match routes to `pending` with the
`content_filter` flag and a seller notification naming the rule
that matched; it never auto-rejects, because false positives on
brand and model names are real. Because rules let the owner edit
listing text after publish, `onListingUpdate` re-runs the filter
whenever the title, description, or specs change on a checked
listing (`recheckContent` in `safety.ts`): flagged text pulls a
live listing back to `pending`, and clean text clears the flag
and returns the listing to `live` when no other routing flag
holds it. Rating text with profanity, contact details, or
payment bait is refused with a reword message (`submitRating`);
support text is only flagged on the ticket (`contentFlagged`),
never refused.

Search rank score (`rankScore`, commit 2, computed in `safety.ts`):
the server scores every listing 0 to 100 for the app's
Recommended sort. The formula is recency (max 40, linear decay
over 14 days from `createdAt`) plus seller rating
(`ratingAvg / 5 * 20`, 0 with no ratings) plus completeness
(video 10, four or more photos 10, a serial on file 5,
GPS-verified pickup location 5) plus price sanity (10 when the
price sits within 0.5x to 2x of the category median, 0 outside,
5 when the category has under 8 samples) plus view velocity
(`min(viewCount, 50) / 50 * 10`). It is computed at publish
inside the checks, recomputed on price edit, and recomputed for
a seller's live listings (bounded 50) whenever their rating
aggregates change through `submitRating` or `hideRating`. The
view term uses `viewCount` at compute time; there is no
per-view recompute. The app sorts fetched results by
`rankScore` descending client-side; the feed query is unchanged.

`reviewListing` (admin claim) may set
`live`/`rejected` from `live` or legacy `pending`. Payment flips a
listing to `sold` (`applyPaymentSuccess`, shared by the webhook and
`verifyPayment`); the hourly `archiveSoldListings` schedule flips `sold`
listings older than 48h to `archived`, after which single-doc reads are
restricted to the seller, the buyer (`soldTo`) and admins
(`firestore.rules`: `allow get` conditional, `allow list` open, since
rules are not filters and the app's queries already exclude non-live
listings). Neither `sold` nor `archived` listings can be deleted
(callables and rules enforce this, an order references them).

### `listingViews/{listingId}_{viewerUid}`

Per-viewer state for the IG-style view counter. Server-only (`allow read,
write: if false` for clients; written by `recordListingView` via Admin SDK).

| Field | Type | Notes |
|---|---|---|
| listingId | string | listings/{id} |
| viewerId | string | users/{uid} |
| lastViewedAt | timestamp | last counted view; drives the 1h per-viewer cooldown |
| views | number | counted views by this viewer (diagnostic) |

View-counting rules (mirrors how Instagram counts reel views):
- A view counts only after the detail screen has been **continuously
  visible for 3 seconds** (IG's video-view threshold), never on screen open.
- The **seller's own views never count** (IG counts self-views; we
  deliberately don't, sellers could otherwise inflate their listings).
- **Replays count** like IG, but a **1-hour per-viewer-per-listing cooldown**
  stops open → back → open tap-spam.
- The increment is **atomic** (transaction) and **server-side**; the old
  client-side `FieldValue.increment` path is removed.

### `listings/{id}/private/details` (owner-only)

Never on the public listing doc. Readable only by the seller and admins
(see `firestore.rules`).

| Field | Type | Notes |
|---|---|---|
| pickupAddress | map | `line1`, `line2` (optional landmark), `city`, `state`, `pincode`; may also carry the seller's `payoutUpi` snapshot from publish |
| serialNumber | string? | full IMEI or serial, owner/admin only, never on the public listing doc; the server indexes its normalized hash in `serialIndex` for duplicate detection |
| pickupLat / pickupLng | number? | full-precision pickup coordinates |
| pickupAccuracyM | number? | GPS accuracy of the fix in metres |
| pickupCapturedAt | timestamp? | when the coordinates were captured |
| pickupPointVersion | number? | starts at 1 at publish, bumps on every `updateListingPickup` |
| locationSource | string? | `gps` or `manual` |
| updatedAt | timestamp | |

### `shiprocketPickups/{sellerUid}`

Versioned Shiprocket pickup locations, one record per seller.
Shiprocket has no API to edit a pickup location's address, so each
address change mints a new versioned nickname. Written only via the
Admin SDK (`ensurePickupLocation` in `shiprocket.ts`); no client rule
exists, so clients can neither read nor write it.

| Field | Type | Notes |
|---|---|---|
| nickname | string | current Shiprocket `pickup_location`: `TREGA-<uid>` (v1), then `TREGA-<uid>-v2`, `-v3`, ... |
| version | number | 1 for the first address, incremented on every address change |
| addressHash | string | SHA-256 hex of the normalized address (`line1\|line2\|city\|state\|pincode`, trimmed and lowercased); a matching hash reuses the nickname |
| updatedAt | timestamp | last version minted |

Known limitation: a new version applies only to shipments created
after the address change. Shiprocket orders already created keep
their original pickup location; moving one needs a manual change in
the Shiprocket panel.

### `bids/{id}`
| Field | Type | Notes |
|---|---|---|
| listingId | string | |
| buyerId | string | |
| sellerId | string | |
| amount | number | INR |
| status | string | `open` \| `accepted` \| `rejected` \| `expired` \| `countered`, a `rejected` buyer may send a new offer (only one `open` offer per buyer+listing) |
| counterAmount | number? | seller counter-offer |
| createdAt / acceptedAt | timestamp? | |

### `orders/{id}`
| Field | Type | Notes |
|---|---|---|
| listingId | string | |
| listingTitle | string | snapshot of the listing title, written at acceptance by `acceptBid`; the order card falls back to it when the listing was deleted |
| listingPhotoUrl | string? | purchase-time snapshot of the listing's first photo, same fallback; absent when the listing had no photo |
| bidId | string? | set when the order came from an accepted bid |
| buyerId / sellerId | string | |
| amount | number | INR, always set server-side |
| buyerTotal | number? | INR, what the buyer pays (item price + buyer fee + GST + delivery buyer-share); the Cashfree `order_amount`. Absent until checkout fills it in on the order created at acceptance |
| fees | map? | absent until checkout. Full breakdown, all INR, computed server-side by `quoteFees`: `promoActive`, `sellerPct`, `buyerPct`, `gstPct`, `sellerCommission`, `sellerCommissionGst`, `buyerFee`, `buyerFeeGst`, `deliveryFlat`, `deliveryBuyerShare`, `deliverySellerShare`, `tds` (1% of gross), `sellerPayout` (what the seller receives), `buyerTotal` |
| currency | string | `INR` |
| paymentStatus | string | `PENDING` \| `SUCCESS` \| `FAILED` \| `USER_DROPPED` \| `CANCELLED`. `PENDING` from acceptance through the 24 hour payment window; `CANCELLED` when the window ends unpaid or the seller cancels the acceptance. A late payment on a cancelled order flips it to `SUCCESS` with `latePaymentAfterCancel: true` for manual refund, with no sale side effects |
| status | string | `placed` → `pickup_scheduled` → `picked_up` → `in_transit` → `out_for_delivery` → `delivered`, plus `cancelled`, `returned` |
| deliveredAt | timestamp? | start of the 72-hour support window and the settlement clock; set by the buyer confirm (`confirmDelivery`) or by the 48-hour auto-confirm sweep, never rewritten. Legacy orders stamped it at courier delivery and keep that value |
| courierDeliveredAt | timestamp? | when the courier or an admin first marked the order delivered; set-once |
| buyerConfirmedAt | timestamp? | when the buyer confirmed receipt via `confirmDelivery` |
| deliveryProof | string? | `buyer_confirmed` or `courier_timeout` (the 48-hour sweep confirmed it) |
| aggregatesCounted | boolean? | set once when the order's completed sale and purchase were counted into the user aggregates |
| metricsCounted | boolean? | set once when the order's amount was counted into `metricsCounters/global.gmvPaid, paidOrders (count of the same completed sales, the dispute-rate denominator)` by `applyPaymentSuccess`; late payments on cancelled orders are never counted |
| statusHistory | array? | order timeline: `{status, at, by: system\|buyer\|seller\|admin\|courier, note?}` entries appended on every status or payment transition by `appendStatusHistory` (`orderHistory.ts`); absent on legacy orders, whose timeline falls back to the existing timestamp fields |
| cfOrderId | number? | Cashfree order id |
| cfOrderRef | string? | our `trega_<orderId>` reference |
| paymentSessionId | string? | for the Cashfree SDK |
| deliveryAddress | map? | buyer delivery address from checkout: `name`, `phone`, `line1`, `line2?`, `city`, `state`, `pincode` (required when the order came from an accepted bid) |
| deliveryType | string? | `standard` \| `express`, set server-side at checkout; `express` only when same-city express eligibility validates. Absent until checkout |
| acceptedAt | timestamp? | when the seller accepted the offer, stamped by `acceptBid` on the order it creates |
| paymentDeadline | timestamp? | end of the 24 hour payment window (acceptance + 24h). Checkout after this is refused; the hourly sweep cancels the order |
| cancelledAt | timestamp? | when an unpaid order was cancelled (payment timeout or seller cancel) |
| cancelReason | string? | `payment_timeout` \| `seller_cancelled` |
| latePaymentAfterCancel | boolean? | true when money arrived after the order was cancelled; manual refund, no shipment, listing not marked sold |
| trackingNote | string? | latest fulfillment note |
| srOrderId / srShipmentId | number? | Shiprocket order / shipment ids, written when the shipment is created (see Shiprocket below) |
| awbCode | string? | courier AWB, written on AWB assignment (this debits the Shiprocket wallet) |
| courierName | string? | e.g. `Delhivery Surface` |
| shipmentStatus | string? | creation state machine: `awaiting_parcel` \| `creating` \| `pickup_scheduled` \| `failed` \| `manual` (`awaiting_parcel` = paid standard order waiting up to 12h for the seller's parcel size; `manual` = express order, team books Shiprocket Quick by hand, no automatic shipment); absent until the payment flip |
| shipmentStep | string? | last step reached: `pickup_location` \| `create_order` \| `assign_awb` \| `request_pickup` \| `done` |
| shipmentError | string? | failure message when `shipmentStatus` is `failed`; deleted on success |
| weightKg | number? | packed parcel weight in kg, written by the `submitParcelInfo` callable after the sale; absent until the seller answers |
| lengthCm / breadthCm / heightCm | number? | packed box dimensions in cm, same capture |
| parcelDeadline | timestamp? | end of the 12-hour parcel hold, stamped when the order starts waiting; the hourly `shipAwaitingParcels` sweep ships the order with category defaults after this time |
| parcelRemindersSent | number? | count of parcel reminder notifications sent by the hourly sweep, one every 2 hours up to 5, stopping when parcel fields exist |
| parcelLastReminderAt | timestamp? | when the latest parcel reminder was sent |
| pickupScheduledDate | string? | Shiprocket pickup date string |
| etd | string? | estimated delivery date string from Shiprocket |
| paidAt | timestamp? | |
| disputeStatus | string? | `open` \| `resolved`; absent = no report. Set by the dispute callables, never by clients |
| settlementStatus | string? | payout record: `pending` (delivered, inside the window) → `eligible` (window passed, no open report) → `paid`; `held` while a report is open or the order was returned after delivery; `cancelled` when a report resolves in the buyer's favor. Absent on orders delivered before settlement tracking shipped (the admin may mark those paid directly) |
| settlementPaidAt | timestamp? | when the admin marked the payout sent |
| settlementReference | string? | UPI payment reference recorded by the admin |
| refundStatus | string? | `refunded` when a report resolves in the buyer's favor; the money itself is returned through the Cashfree dashboard |
| refundReference | string? | refund reference recorded by the admin |
| createdAt | timestamp | |

Delivery rule (2026-12-19): when the courier or an admin marks an
order delivered, the backend sets `courierDeliveredAt` (set-once),
moves `status` to `delivered`, opens the settlement record
(`settlementStatus: pending`), and notifies the buyer
(`delivery_confirm_needed`) to confirm receipt. The buyer confirm
(`confirmDelivery`) sets `buyerConfirmedAt`, `deliveredAt` to the
confirm time and `deliveryProof: buyer_confirmed`, which starts the
72-hour support window, and notifies the seller
(`delivery_confirmed`). If the buyer does not confirm within 48
hours of `courierDeliveredAt`, the hourly sweep (riding
`releaseSettlements` in `disputes.ts`) sets
`deliveredAt = courierDeliveredAt + 48h` and
`deliveryProof: courier_timeout`, starting the window then. Disputes
use `deliveredAt` when set, else `courierDeliveredAt`, so a buyer
can always report a problem once the courier says delivered;
settlement release uses `deliveredAt` as before. Legacy orders with
`deliveredAt` already stamped at courier delivery are untouched:
confirming one only records `buyerConfirmedAt`.

### `disputes/{orderId}` (one report per order, doc id = order id)

Written only by the `fileDispute` / `resolveDispute` callables; clients
never write dispute docs directly (see `firestore.rules`).

| Field | Type | Notes |
|---|---|---|
| orderId / listingId | string | |
| buyerId / sellerId | string | |
| amount | number | INR, the order amount |
| reason | string | `not_as_described` \| `damaged` \| `wrong_item` \| `other` |
| description | string | 10 to 1000 chars, the buyer's account of the problem |
| photoUrls | string[] | 0 to 4 evidence photos under `disputeEvidence/{orderId}/` in Storage |
| status | string | `open` \| `resolved_buyer` \| `resolved_seller` |
| filedAt | timestamp | must be within 72 hours of the order's `deliveredAt` (or `courierDeliveredAt` when the buyer has not confirmed yet), enforced server-side |
| resolvedAt | timestamp? | |
| resolutionNote | string? | admin's note |
| refundReference | string? | recorded when resolved in the buyer's favor |

Filing freezes the settlement (`settlementStatus: held`) until resolved.
Resolving in the seller's favor releases it (`eligible`) at once, the
single allowed report is spent. Resolving in the buyer's favor cancels
the payout and records the refund.

### `ratings/{orderId}_{raterUid}`

One rating per side per order, enforced by the doc id. Written only
by the `submitRating` callable; `hideRating` (admin) toggles
visibility and recomputes the ratee aggregates over visible ratings.

| Field | Type | Notes |
|---|---|---|
| orderId / listingId | string | |
| raterUid / rateeUid | string | |
| raterRole | string | `buyer` or `seller` |
| stars | number | integer 1 to 5 |
| text | string? | optional, max 300 chars |
| hidden | boolean | admin moderation; hidden ratings are readable only by admins and the author (rules) |
| createdAt | timestamp | |

Profile rating lists query by `rateeUid` (single-field) and sort in
code; no composite index is needed at this scale.

### `bannedIdentities/{id}`

Ban records so a banned person cannot return on a fresh account.
Doc id is the phone hash when a phone is known, else `uid_{uid}`.
Written only by `banUser` / `unbanUser`; admin-read in rules.
Account deletion deliberately keeps these records.

| Field | Type | Notes |
|---|---|---|
| phoneHash | string? | sha256 hex of `trega-phone:` plus the E.164 phone |
| aadhaarFingerprint | string? | the existing KYC fingerprint, or null when the user never verified |
| uid | string | the banned account |
| reason | string | admin-supplied |
| bannedBy | string | admin uid |
| bannedAt | timestamp | |
| active | boolean | false after an unban |

Enforcement: `requestAadhaarOtp` refuses a banned account or an
active phone-hash ban; `verifyAadhaarOtp` refuses an active
fingerprint ban before calling the provider; `placeBid` and
`acceptBid` refuse a banned caller; listing creation is blocked in
rules and rejected by the publish checks. `banUser` also rejects
the user's live and pending listings and cancels their open bids
(placed and received); accepted bids are left to the hourly expiry
sweep, which cancels the unpaid order.

### `savedSearches/{searchId}`

Written only by the `saveSearch` / `deleteSavedSearch` callables
(cap 10 per user, enforced in the callable). Owners read their own.

| Field | Type | Notes |
|---|---|---|
| uid | string | |
| query | string | lowercase substring matched against the listing title, may be empty |
| categoryId | string? | null matches every category |
| maxPrice | number? | INR cap, null means no cap |
| city | string? | lowercase city, null means any |
| createdAt | timestamp | |
| lastNotifiedAt | timestamp? | last match notification; a search that notified within 30 minutes is skipped |

Matching runs when a listing becomes live: candidates come from
single-field queries on `categoryId` (the listing's category, plus
explicit null), then query, price and city are filtered in code.
Each user gets at most one `saved_search_match` notification per
listing. The whole match is a no-op while `flags.savedSearchAlerts`
is off.

### `categoryStats/{categoryId}`

Server-maintained category price medians feeding the
`price_below_market` check. Recomputed when a listing goes live,
leaves live, or changes price or category while live, from the
newest 200 live listings in the category (existing
`status + categoryId + createdAt` index; no new index needed).
Admin-read in rules.

| Field | Type | Notes |
|---|---|---|
| medianPrice | number | median live price in INR, 0 when empty |
| sampleSize | number | live listings in the recompute window |
| updatedAt | timestamp | |

### `serialIndex/{sha256}`

Duplicate-serial index. Doc id is the sha256 hex of the normalized
serial (uppercase, spaces and dashes removed); the serial itself
stays in `listings/{id}/private/details`. Functions-only in rules,
like `aadhaarIndex`.

| Field | Type | Notes |
|---|---|---|
| listingId | string | listing currently holding the serial |
| sellerId | string | its seller |
| updatedAt | timestamp | |

The publish checks claim the index in the same transaction as the
listing write: a different seller holding the serial flags
`duplicate_serial` and routes the listing to review; the same
seller relisting their own item just moves the pointer.

### `supportTickets/{ticketId}` and `supportTickets/{ticketId}/messages/{msgId}`

In-app support conversations with the Trega team (commit 2).
This is support communication only; buyer-seller chat does not
exist in Trega. Written only by the support callables; the owner
reads their own tickets and messages, admins read all
(`firestore.rules`).

| Field | Type | Notes |
|---|---|---|
| uid | string | ticket owner |
| category | string | `order` \| `payment` \| `listing` \| `kyc` \| `account` \| `other` |
| subject | string | 1 to 120 chars |
| status | string | `open` (waiting on the team) \| `answered` (team replied last) \| `closed` |
| orderId / listingId | string? | optional linked order (must be the caller's) or listing |
| unreadForUser / unreadForAdmin | boolean | set by whichever side replied last; cleared on close |
| contentFlagged | boolean | server-written: subject or message text matched the content filter. Flag only, support access is never refused. Sticky once true |
| contentFlagCategories | string[]? | filter categories that matched (`profanity`, `prohibited_item`, `contact_info`, `off_platform`), present only when flagged |
| createdAt / updatedAt / lastMessageAt | timestamp | |
| closedAt / closedBy | timestamp? / string? | `admin` or `user` |

Message fields: `from` (the uid, or `admin`), `fromUid`, `text`
(1 to 2000 chars, optional when a photo carries the message),
`photoUrl?`, `createdAt`. Photo flow: the ticket is created
first, the client uploads to `supportMedia/{ticketId}/` in
Storage, then a reply attaches the URL; the callable accepts a
photo URL only when its path sits under that ticket's prefix.
Closed tickets refuse replies. An admin reply or close notifies
the owner with type `support_reply` and `data.ticketId`.

### `adminAlerts/{alertId}`

Operational alerts from the hourly `opsAlertSweep` (commit 2).
Ops alerts have no mail path of their own, so they surface in the
admin panel only; user transactional mail is the separate
`mailOutbox` path below. Admin read, callable-only writes
(`ackAdminAlert`).

| Field | Type | Notes |
|---|---|---|
| type | string | `shipment_failed` \| `payment_stuck` \| `webhook_silent` \| `dispute_ageing` \| `referral_fraud` |
| severity | string | `high` \| `medium` |
| refId | string | the order, dispute, payout or referral id the alert is about |
| message | string | plain-language summary for the admin |
| status | string | `open` \| `acknowledged` |
| dedupeKey | string | `${type}:${refId}`; one open alert per key, later sweeps refresh `lastSeenAt` and `message` instead of duplicating |
| createdAt / lastSeenAt | timestamp | |
| acknowledgedAt / acknowledgedBy | timestamp? / string? | set by `ackAdminAlert` |

Sweep checks (single-field queries, in-code filters): shipment
booking failed over 1 hour ago (age from the `shipment_failed`
status-history entry, falling back to `paidAt`); orders still
`placed` and unpaid over 2 hours past `paymentDeadline` (the
expiry sweep should have cancelled them); paid orders over 1
hour old still `placed` with no `shipmentStatus` at all (the
webhook-silent heuristic: `awaiting_parcel` and `manual` count
as progress); disputes open over 48 hours; referral payouts
held with fraud flags; blocked referrals carrying fraud flags.
Acknowledging closes the dedupe window, so a problem that
persists raises a fresh alert on the next sweep.

### `metricsCounters/global`

Maintained dashboard counters (commit 2), one doc. Admin read,
function-only writes. Counters move with `FieldValue.increment`
in the same batches that flip the underlying state:

| Field | Notes |
|---|---|
| listingsLive / listingsPending | adjusted on every listing status flip by the `onListingUpdate` trigger diff (publish checks, review, bans, price routing, sold flips, serial rechecks) and on the delete paths |
| offersTotal | incremented by `placeBid` |
| ordersByStatus | map keyed by order status; `acceptBid` counts the new order as `placed`, the orders update trigger counts every later transition |
| gmvPaid | sum of `amount` for completed sales, counted once in `applyPaymentSuccess` behind the `metricsCounted` marker; late payments on cancelled orders are excluded (manual refund pending) |
| disputesTotal / disputesOpen | `fileDispute` / `resolveDispute` |
| settlementsPendingTotal | sum of `sellerPayout` over eligible unpaid settlements; added on eligible flips, removed when a dispute holds an eligible settlement or the admin marks it paid |
| settlementsPaidTotal | sum of `sellerPayout` over paid settlements, including the legacy mark-paid path |
| recomputedAt / recomputeTruncated / recomputeScanned | set by `recomputeMetrics` |

Counters can drift (account deletion removes listings and
orders outside these paths). `recomputeMetrics` (admin) rebuilds
every counter from bounded scans (2000 docs per collection,
`count()` aggregation for bids with a bounded fallback) and
reports truncation honestly; the dashboard labels the numbers
as all-time maintained counters with the recompute time.

### `referrals/{inviteeUid}`

Referral attribution and reward state (commit 2). The doc id is
the invitee uid, which enforces one reward per invited account.
Written only by the referral callables and the hourly reward
sweep; either party or an admin may read.

| Field | Type | Notes |
|---|---|---|
| referrerUid / inviteeUid | string | |
| code | string | the code used |
| status | string | `attributed` \| `ordered` (invitee has a paid qualifying order that has not cleared) \| `rewarded` \| `rewarded_invitee_only` (invitee paid, referrer at cap) \| `blocked` |
| blockReason | string? | `duplicate_identity` \| `self_referral` \| `banned` \| `account_missing` |
| fraudFlags | string[] | admin-visible flags, e.g. `duplicate_identity`, `self_referral`; empty when clean |
| inviteePhoneHash | string? | sha256 of the invitee phone with the `trega-phone:` prefix, the identity dedupe key |
| qualifyingOrderId | string? | the order that earned the reward |
| referrerCapped | boolean? | true when the reward landed as `rewarded_invitee_only` |
| createdAt / rewardedAt / blockedAt | timestamp? | |

Reward rule: the invitee's first order with agreed price at
least Rs 500 whose settlement is `eligible` or `paid` and which
is not dispute-refunded (`refundStatus` refunded or an open
dispute disqualifies). Eligible or paid means delivered, the 72
hour support window closed, and no open dispute. The hourly
`processReferralRewards` sweep scans `attributed` and `ordered`
referrals (bounded 200), re-checks bans and identity matches,
marks `ordered` when a qualifying order is paid but not yet
cleared, and creates the payouts on qualification.

Anti-abuse, enforced server-side: attribution only when
`referredBy` is unset and the account is at most 7 days old;
self-referral refused on same account, same phone hash, or same
Aadhaar fingerprint (`kycVerifications`), checked at attribution
and again in the sweep because KYC can land after signup; a
phone identity already rewarded on another account blocks with
`duplicate_identity` and a fraud flag, and never consumes a
referrer cap slot; banned accounts on either side earn nothing.
Referrer cap: at most `flags.referralRewardCap` rewards per
referrer (default 10, at most Rs 1,000). The counter
`users.referralRewardsEarned` increments in the same transaction
that creates the referrer payout, so concurrent qualifications
cannot both take the last slot. The 11th qualifying invite
creates only the invitee payout and marks the referral
`rewarded_invitee_only`; the invitee's own Rs 100 is never
capped by the referrer cap. With `flags.referralProgram` off,
attribution still works and the sweep creates no payouts.

### `referralPayouts/{payoutId}`

Rs 100 UPI payout records, ids `{inviteeUid}_referrer` and
`{inviteeUid}_invitee` so the sweep is idempotent. Owners read
their own, admins read all; a UPI ID is never readable by
another user.

| Field | Type | Notes |
|---|---|---|
| uid | string | payout owner |
| referralId | string | the invitee uid (referrals doc id) |
| orderId | string | qualifying order |
| role | string | `referrer` \| `invitee` |
| amount | number | 100 |
| upiId | string? | normalized lowercase; reused from `users/{uid}/private/payout` when saved, else added via `submitPayoutUpi` |
| status | string | `pending_details` (no UPI yet, or held by a fraud flag) \| `ready` \| `paid` \| `rejected` |
| fraudFlags | string[] | `duplicate_upi` when another user already holds this UPI ID on a ready or paid payout; the payout stays `pending_details` until an admin pays it after review or rejects it |
| rejectReason | string? | admin reason, shown to the user |
| createdAt / readyAt / paidAt | timestamp? | |
| utr | string? | UPI reference recorded by `markReferralPayoutPaid` |
| paidBy / rejectedBy | string? | admin uid |

The transfer itself is a manual UPI payment by the team;
`markReferralPayoutPaid` is the record, mirroring settlement
payout conventions. Copy promises payment "after admin
verification" only, never instantly. `submitPayoutUpi` validates
a loose `name@bank` shape, re-checks the duplicate-UPI guard,
and optionally saves the ID to the private payout doc when the
user consents (`saveForReuse`).

### `referralCodes/{code}`

Code claim docs `{uid, createdAt}` that make referral codes
unique; claimed in a transaction by `getReferralInfo`.
Functions only, no client reads or writes.

### `kycVerifications/{uid}`
| Field | Type | Notes |
|---|---|---|
| refId | string? | BulkPe reference (opaque, safe) |
| status | string | `otp_sent` \| `verified` \| `failed` |
| name | string? | from Aadhaar on VALID, the only provider demographic kept |
| ageVerified | boolean? | true when the provider date of birth proved the seller is 18 or older; the date of birth is computed in memory at verify time and never stored. Date of birth, gender, care-of and address are not persisted (legacy values are deleted on re-verify and by `cleanupLegacyKycFields`) |
| failureReason | string? | `under_18` when verification failed the 18-plus gate, `age_unproven` when the provider response could not prove age; absent on success |
| requestedAt / verifiedAt / failedAt | timestamp? | |
| consentAt | timestamp? | set on OTP request, the app gates the Aadhaar field behind an explicit consent checkbox, so requesting the OTP means consent was given |
| aadhaarFingerprint | string? | salted HMAC-SHA256 of the Aadhaar (never the number); used for the duplicate-KYC check |
| method | string? | `manual` when verified/rejected by an admin via `setUserKycStatus` (absent for Aadhaar flow) |
| verifiedBy | string? | admin uid who manually verified/rejected |
| reviewedAt | timestamp? | when the admin manually verified/rejected |
| note | string? | admin's note on manual verify/reject |

Client reads: owner-only, plus admins (the admin panel shows how each
user was verified).

### `aadhaarIndex/{fingerprint}`
Duplicate-KYC guard. Doc ID is the salted fingerprint of an Aadhaar number; the number itself is never stored anywhere.

| Field | Type | Notes |
|---|---|---|
| uid | string | the account that verified this Aadhaar |
| verifiedAt | timestamp | |

`verifyAadhaarOtp` claims the fingerprint in a transaction: if the doc already exists under a **different** uid, verification is rejected with `already-exists` ("already verified on another Trega account"). The check runs at verify time (not OTP-request time) so a bare Aadhaar number can't be used to probe whether it's taken. Client access is fully denied in `firestore.rules`, only the callable (Admin SDK) touches it. Same uid re-verifying is idempotent and allowed.

Never store `photo_link` / XML blobs here.

### `adminNotifications/{id}`
| Field | Type | Notes |
|---|---|---|
| type | string | `listing_review`, … |
| listingId | string? | |
| title / message | string | |
| read | boolean | |
| createdAt | timestamp | |

### `users/{uid}/notifications/{id}` (server-written inbox)

| Field | Type | Notes |
|---|---|---|
| title / body | string | |
| type | string | `bid_received` \| `outbid` \| `bid_accepted` \| `bid_rejected` \| `listing_flagged` \| `kyc_verified` \| `kyc_rejected` \| `order_update` \| `shipment_update` \| `payment_received` \| `fulfillment_update` \| `dispute_filed` \| `dispute_resolved` \| `settlement_paid` \| `acceptance_expired` \| `price_drop` \| `saved_search_match` \| `rating_received` \| `delivery_confirmed` \| `delivery_confirm_needed` \| `parcel_info_received` \| `shipment_booked` \| `picked_up` \| `out_for_delivery` \| `support_window_ending` \| `settlement_eligible` \| `support_reply` \| `referral_reward_ready` \| `referral_payout_paid` \| `referral_payout_rejected` \| legacy `bid`/`order`/`listing` |
| read | boolean | clients may only flip this (see `firestore.rules`) |
| createdAt | timestamp | |
| data | map | deep-link payload the app opens on tap: `listingId` / `bidId` / `orderId` / `ticketId` / `payoutId` (only the relevant keys are set) |
| pushSent | boolean | set by the `onNotificationCreate` trigger when it claims FCM delivery; stops a trigger redelivery from double-sending the push |

Push delivery is async (perf fix, 2026-11-13): callables only write the
inbox doc and return. The `onNotificationCreate` trigger fires on every
new doc and sends the matching FCM push, claimed via `pushSent`. The
push honors `settings.pushTransactional` (legacy
`settings.notifications` as fallback): when off, the inbox doc stands
and only the tray push is skipped. Campaign pushes are separate,
marketing-opt-in only, and never enter the inbox.

Tap targets (see `trega_app/lib/core/notifications/notification_router.dart`):
`bid_received` → Offers Received tab · `outbid` → listing detail ·
`bid_accepted` → checkout · `bid_rejected` → My Offers tab ·
`listing_flagged` → My Listings · `kyc_verified`/`kyc_rejected` → KYC screen ·
`order_update` → order tracking · `parcel_info_needed` → order tracking.

Writers (all in `trega_functions/src/marketplace.ts`):
- `onBidCreate` trigger → `bid_received` to the seller; `outbid` to the
  previous highest bidder when beaten.
- `acceptBid` callable → `bid_accepted` to the winner ("pay within 24h");
  `bid_rejected` to the auto-rejected losers.
- `reviewListing` callable → `listing_flagged` to the seller on takedown.
- `expireAcceptances` schedule → `acceptance_expired` to the buyer and
  the seller when an accepted offer lapses unpaid after 24 hours.

Writers (in `trega_functions/src/payments.ts`):
- `applyPaymentSuccess` (webhook + `verifyPayment`) → `payment_received`
  to the buyer ("Order confirmed") and the seller ("Your item sold").

Writers (in `trega_functions/src/admin.ts`):
- `setUserKycStatus` callable → `kyc_verified` / `kyc_rejected` to the user
  when the admin manually verifies or rejects their KYC.
- `updateOrderFulfillment` callable → `fulfillment_update` to the buyer
  and the seller on every manual status or tracking-note change.

Writers (in `trega_functions/src/disputes.ts`):
- `fileDispute` callable → `dispute_filed` to the seller.
- `resolveDispute` callable → `dispute_resolved` to the buyer and the
  seller, with the outcome.
- `markSettlementPaid` callable → `settlement_paid` to the seller.

Writers (feature build 2026-12-19):
- Publish checks (`safety.ts`) → `listing_flagged` to the seller when
  a listing lands in `pending` ("under review") or is rejected.
- `editListingPrice` → `price_drop` to favouriters (`likedBy`) when
  the price drops and the listing stays live.
- Saved-search matching (`alerts.ts`, on a listing going live) →
  `saved_search_match` to matching buyers.
- `submitRating` → `rating_received` to the ratee.
- `confirmDelivery` → `delivery_confirmed` to the seller.
- `updateOrderFulfillment` (admin delivery mark) →
  `delivery_confirm_needed` to the buyer, `fulfillment_update` to
  the seller. The courier webhook path sends the same
  `delivery_confirm_needed` when the courier marks delivery.
- `banUser` → `listing_flagged` to the banned user ("account
  banned") and `bid_rejected` to buyers whose open bids on the
  banned seller's listings were cancelled.
- Order workflow (shiprocket.ts / disputes.ts): `parcel_info_received`,
  `shipment_booked`, `picked_up`, `out_for_delivery`,
  `support_window_ending` (once, 48h into the support window) and
  `settlement_eligible` (when a payout becomes payable).

Writers (commit 2, 2026-12-19):
- `replySupportTicket` / `closeSupportTicket, markSupportTicketRead (clears the caller side unread flag on thread open)` (admin side) →
  `support_reply` to the ticket owner, `data.ticketId` deep-links
  to the ticket thread.
- `processReferralRewards` → `referral_reward_ready` to each
  payout owner ("Add your UPI ID to receive your Rs 100" while
  `pending_details`, the ready wording when a saved UPI applies),
  `data.payoutId`.
- `markReferralPayoutPaid` → `referral_payout_paid` with the UTR;
  `rejectReferralPayout` → `referral_payout_rejected` with the
  reason. A capped referrer gets no reward notification for the
  invite that crossed the cap; the app shows the limit from
  `getReferralInfo` progress instead.

Writers (in `trega_functions/src/shiprocket.ts`):
- `onOrderPaid` trigger → `parcel_info_needed` to the seller on
  payment, asking for the packed weight and box size (standard orders
  wait for the answer, express orders need it for the manual Quick
  booking).
- `onOrderPaid` trigger → `shipment_update` to the buyer and the seller
  when pickup is scheduled.
- `courierTracking` webhook → `shipment_update` to the buyer on
  delivery (with the 72-hour window note), and to both parties on a
  return.

### `reports/{reportId}` (user-submitted, reactive moderation)

Reports cover listings, ratings, and user profiles (Guideline
1.2). Doc IDs guarantee one report per user per target: listings
keep the legacy `{listingId}_{reporterId}`, ratings use
`rating_{ratingId}_{reporterId}`, users use
`user_{targetUid}_{reporterId}`.

| Field | Type | Notes |
|---|---|---|
| targetType | string | `listing` \| `rating` \| `user`. Absent only on legacy listing reports from builds before targetType shipped; readers treat absent as `listing` |
| targetId | string | the reported listing, rating, or user ID |
| listingId | string? | listing reports only, equal to `targetId`; kept so older readers and the deletion sweep keep working |
| reporterId | string | users/{uid}, must equal the writer's uid |
| reason | string | fixed set: Spam or misleading / Fraud or scam / Inappropriate content / Wrong category / Abusive behavior / Abusive language |
| createdAt | timestamp | must equal the server time (`request.time` in rules) |

Clients may only create; reads are admin-only
(`firestore.rules`). The create rule validates the doc ID
pattern, the reason set, and that the target exists, so invented
target IDs cannot flood the moderation queue. Moderation acts on
the target: listing reports take the listing down through
`reviewListing`, rating reports hide the rating through
`hideRating`, user reports lead to `banUser` where warranted.
The terms commit to acting on reports within 24 hours, so the
queue is staffed to that standard. Account deletion removes
reports the user filed and reports about the user, their
listings, and ratings they received.

### `campaigns/{id}` (marketing push history, server-written)

| Field | Type | Notes |
|---|---|---|
| title / body | string | push text (title ≤ 100, body ≤ 300 chars) |
| imageUrl | string? | https image shown in the Android push |
| linkType | string | `none` \| `listing` \| `category` |
| listingId / categoryId / categoryName | string? | deep-link target |
| recipients / sent / failed | number | distinct-token audience among users whose permission covers offers (`pushMarketing === true`, or absent with a live token) + FCM delivery counts |
| skippedNoConsent | number? | users holding a token who were not sent to because they explicitly turned offers off (`pushMarketing === false`) |
| createdBy | string? | admin uid |
| createdAt | timestamp | |

Written only by the `sendCampaign` callable; admin-read only in rules.
One doc per send, this is the admin panel's campaign history. Campaign
pushes are promotional: only users whose unified notification
permission covers offers receive them (see `pushMarketing` above);
an explicit off in Settings always excludes.

### `mailOutbox/{id}` (transactional mail queue, server-only)

Queued transactional mail to users (order updates and receipts),
sent from `orders@trega.in` to the recipient's `users/{uid}.email`.
Users with no email on file (absent, null or empty) are skipped, mail
never blocks the order flow, and push plus the in-app inbox stay the
primary channels. Written and drained only by Cloud Functions;
`firestore.rules` denies all client reads and writes, since queued
mail carries recipient addresses and order details.

| Field | Type | Notes |
|---|---|---|
| toUid | string | recipient user |
| toEmail | string | recipient address, copied from `users/{uid}.email` at queue time |
| toName | string | recipient display name snapshot, may be empty |
| template | string | mail template key, e.g. `offer_accepted`, `order_confirmed`, `pack_order`, `delivered`, `payout_sent` |
| orderId | string | the order the mail is about; doc ID is `${template}:${orderId}:${side}` |
| variables | map | template variable snapshot at queue time |
| status | string | `queued` \| `sending` \| `sent` \| `failed` \| `duplicate` |
| attempts | number | send attempts so far |
| providerMessageId | string? | ZeptoMail message id when returned |
| lastError | string? | last send error when a send fails, e.g. `missing_token` |
| createdAt / sentAt | timestamp / timestamp? | queued time, and sent time once delivered to the provider |

### `mailSent/{dedupeKey}` (sent-mail dedupe, server-only)

One record per transactional mail actually sent. The doc ID is the
dedupe key for the event (one mail per order event per recipient),
written in the same step that sends, so retries and racing triggers
check here first and never mail the same event twice. Functions
only; `firestore.rules` denies all client reads and writes.

| Field | Type | Notes |
|---|---|---|
| uid | string | recipient user |
| to | string | address the mail was sent to |
| type | string | same mail kind as `mailOutbox.type` |
| refId | string? | the order (or other record) the mail was about |
| sentAt | timestamp | |

### `reviews/{id}`
| Field | Type | Notes |
|---|---|---|
| orderId / listingId | string | |
| reviewerId / revieweeId | string | |
| rating | number | 1-5 |
| comment | string? | |
| createdAt | timestamp | |

## Cloud Functions callables (region `asia-south1`)

Offer / checkout flow (`trega_functions/src/marketplace.ts`, `payments.ts`):

- `placeBid({listingId, amount})`, guards: listing must be `live`; buyer must
  not be the seller; neither side may have blocked the other (a
  block in either direction refuses with the neutral message
  "This offer cannot be placed."); at most **one open offer per buyer per listing** (a
  rejected buyer may offer again). No Aadhaar gate for buyers since
  2026-11-04 (KYC is sellers-only; buyers are phone-OTP verified). Writes the bid (`status: open`) and bumps
  `highestBid`/`bidCount` when appropriate.
- `acceptBid({bidId})`, seller only; the listing must be `live` and have no
  `acceptedBidId` yet (accepting is exclusive). Marks the bid `accepted`,
  sets `listings/{id}.acceptedBidId` (reserves the listing for the winner
  until they pay), rejects the other open bids, and creates the order doc
  in the same transaction: `status: placed`, `paymentStatus: PENDING`,
  `acceptedAt`, `paymentDeadline` (acceptance + 24h), no fees or address
  yet. The admin panel shows it under Payment pending during the window.
  The winner's listing page then shows the single "Buy Now at ₹X" button
  → checkout, which reuses that order doc. The winner has 24 hours to
  pay: the hourly `expireAcceptances` schedule flips unpaid accepted
  bids to `expired`, clears the reservation so the listing is open for
  offers again, and cancels the unpaid order (`status: cancelled`,
  `paymentStatus: CANCELLED`, `cancelReason: payment_timeout`), skipping
  bids with a SUCCESS order or a payment in flight in the last 30
  minutes. The same run sweeps orphan unpaid `placed` orders older than
  24 hours whose bid is missing or no longer `accepted`.
- `rejectBid({bidId})`, seller only; bid must be `open`. Marks it
  `rejected`; the buyer is notified and may send a new offer.
- `cancelAcceptance({bidId})`, seller only; bid must be `accepted` and the
  listing still `live`. Marks the bid `rejected`, clears
  `listings/{id}.acceptedBidId`, cancels the unpaid order behind the
  acceptance (`cancelReason: seller_cancelled`), notifies the buyer; the
  listing is open for offers again (used when the winner never pays).
- `deleteOwnListing({listingId})`, seller only; the caller must own the
  listing, it must not be `sold`, and it must have no `acceptedBidId` (an
  accepted offer reserves the listing for the winner until they pay).
  Deletes the bids, the doc plus its `private` subcollection, and the
  media files. The admin takedown `deleteListing` shares the same deletion
  and additionally notifies the seller. Firestore rules enforce the same
  guards on direct client deletes.
- `createCashfreeOrder({listingId?, bidId?, customerPhone, deliveryAddress?})`
 `deliveryAddress` is required when `bidId` is set (accepted-offer
  checkout), validated server-side and stored on the order; the `bidId` path
  charges exactly the accepted bid amount. Checkout reuses the unpaid
  order created at acceptance (fees, `buyerTotal`, address, delivery type
  filled in, `paymentStatus` back to `PENDING` after a failed or dropped
  attempt); older accepted bids with no order doc get one created. If
  Cashfree order creation itself fails, `paymentStatus` stays `PENDING`
  so the buyer can retry inside the window. Checkout is refused once the
  bid's `acceptedAt` is older than 24 hours. The listing must still be
  `live`: the bid stays `accepted` after payment, so without this check
  a second checkout on the same bid would charge again for a sold item.
- `verifyPayment({orderId})`, server-side payment verification. The app
  calls this after the Cashfree SDK reports success and shows its success UI
  ONLY when this returns `paymentStatus: "SUCCESS"`. The server asks
  the Cashfree Orders API directly (secret key) and applies the same sale
  side-effects as the webhook (order → SUCCESS, listing → sold, other open
  bids rejected), idempotent, so the webhook and the verifier can safely
  race. The on-device SDK callback alone is never treated as proof of
  payment (a user pressing back / a failed payment surfaces through the
  SDK error callback, never as success).

KYC (`kyc.ts`): `requestAadhaarOtp` / `verifyAadhaarOtp`, provider errors
are surfaced with their real message (invalid Aadhaar, throttled, provider
outage) instead of a generic failure.

Admin (`trega_functions/src/admin.ts`, `admin` custom claim required):

- `bootstrapAdmin()`, one-shot self-service bootstrap. Grants
  `{admin: true}` to the caller **only** when their verified phone number
  matches the `ADMIN_BOOTSTRAP_PHONE` secret (E.164). After it returns, the
  client refreshes its ID token. The admin panel's login flow exposes this
  as "Claim admin access" on the access-denied screen.
- `setUserKycStatus({uid, status: "verified" | "rejected", note?})`,
  manual KYC verification from the admin panel's Users page. Sets
  `users/{uid}` (`kycStatus`, `verifiedSeller`, `kycNote`), merges a
  `kycVerifications/{uid}` audit record (`method: "manual"`, `verifiedBy`,
  `reviewedAt`, note), and notifies the user (`kyc_verified` /
  `kyc_rejected`). A manually-verified user passes the same seller gate as
  an Aadhaar-verified one (listing creation reads `users/{uid}.kycStatus`;
  making offers needs no KYC since 2026-11-04).
- `updateOrderFulfillment({orderId, status?, trackingNote?})`, advances
  order fulfillment from the admin panel's Orders page. Payment status is
  owned by the Cashfree webhook and cannot be set here. Setting
  `delivered` stamps `courierDeliveredAt` (first delivery only),
  opens the settlement record and asks the buyer to confirm
  (`delivery_confirm_needed`); `deliveredAt` is set by the buyer
  confirm or the 48-hour sweep, per the delivery rule. Setting
  `returned` after delivery holds the payout. Every status change
  appends to `statusHistory`; status or note changes notify the
  parties.
- `resolveDispute({orderId, decision: "buyer" | "seller", note?,
  refundReference?})`, resolves an open delivery report. Buyer favor
  records the refund and cancels the payout; seller favor releases the
  payout at once. Both parties are notified with the outcome.
- `markSettlementPaid({orderId, reference})`, records a payout the team
  sent by UPI (the transfer itself happens outside this system).
  Requires `eligible`, except orders delivered before settlement
  tracking shipped, which may be marked paid directly. Notifies the
  seller with the amount and reference.
- `sendCampaign({title, body, imageUrl?, linkType?, listingId?, categoryId?})`
 broadcasts a custom campaign push to every user with a saved FCM
  token (batched multicast, dead tokens pruned). `linkType: "listing"`
  requires a live listing; `"category"` resolves the category name
  server-side. Writes one `campaigns/{id}` history doc with delivery
  counts; the push is tray-only (never copied into user inboxes).

Disputes + settlement (`trega_functions/src/disputes.ts`):

- `fileDispute({orderId, reason, description, photoUrls?})`, buyer only.
  The order must be `delivered` and inside the 72-hour window from
  `deliveredAt` (falling back to `courierDeliveredAt` before a buyer
  confirm, per the delivery rule); one report per order. Filing
  freezes the settlement (`held`) and notifies the seller. Rate tier
  `disputes`.
- `releaseSettlements` (hourly schedule): flips delivered orders whose
  window passed with no open report from `pending` to `eligible`.
  The same hourly run carries the 48-hour delivery auto-confirm
  sweep and the `support_window_ending` notice.

Safety, ratings and alerts (feature build 2026-12-19, `safety.ts`,
`ratings.ts`, `alerts.ts`, `marketplace.ts`):

- Publish checks are triggers, not callables: `onListingUpdate`
  (checks on media attach, saved-search matching and category stats
  on going live), `onListingPrivateDetailsWrite` (checks re-attempt
  and late-serial recheck), `sweepStaleDrafts` (hourly, drafts older
  than 30 minutes). See the publish sequence under `listings/{id}`.
- `editListingPrice({listingId, price})`, seller only, listing `live`
  or `pending`, price at or above the floor. Sets `price`,
  `previousPrice`, `priceUpdatedAt`; re-runs price sanity (a
  triggered check sends a live listing back to `pending`); recomputes
  `rankScore`; refreshes
  `categoryStats`; notifies `likedBy` favouriters with `price_drop`
  on a drop while the listing stays live. Rate tier `listingEdit`.
  Direct client price writes are blocked in rules.
- `updateListingPickup({listingId, pickupAddress, pickupLat?,
  pickupLng?, pickupAccuracyM?, locationSource?})`, seller only.
  Writes the private pickup fields with a `pickupPointVersion` bump
  and the public `city`, rounded approximate coordinates and
  `locationVerified` (`gps` only). Orders are untouched: Shiprocket
  reads the listing private details at shipment creation with a
  versioned pickup nickname, so an edit before booking applies to
  that shipment and an edit after booking changes nothing. Rate
  tier `listingEdit`.
- `confirmDelivery({orderId})`, buyer only, order `delivered` (or
  `out_for_delivery` with `courierDeliveredAt`). Sets
  `buyerConfirmedAt`; on the first confirm also `deliveredAt`,
  `deliveryProof: buyer_confirmed`, the settlement record and the
  completed sale and purchase aggregates. Idempotent on repeat
  calls. Rate tier `deliveryConfirm`.
- `submitRating({orderId, stars, text?})`, buyer or seller of a
  delivered order (`deliveredAt` set or status `delivered`), one
  rating per side, refused while `flags.ratingsEnabled` is off.
  Rating text matching the content filter (profanity, contact
  details, payment bait) is refused with a reword message.
  Updates the ratee aggregates transactionally, notifies them
  (`rating_received`), and recomputes `rankScore` for the ratee
  seller's live listings. Rate tier `ratings`.
- `blockUser({targetUid})` / `unblockUser({targetUid})`, any
  signed-in user, self-block refused. Block writes
  `users/{uid}/blocked/{targetUid}`, maintains `blockedCount` /
  `blockedByCount`, and rejects every open bid between the pair
  in both directions with neutral rejection notices; accepted
  offers and orders are untouched. Unblock deletes the block doc
  and decrements the counters; rejected offers stay rejected.
  Both are idempotent. Rate tier `blocks`. See the blocked
  subcollection section above for the full rule set.
- `saveSearch({query?, categoryId?, maxPrice?, city?})` and
  `deleteSavedSearch({searchId})`, owner only, cap 10 saved searches
  per user. Rate tier `savedSearches`.
- `banUser({uid, reason})` / `unbanUser({uid})` (admin): see
  `bannedIdentities` above. Rate tier `adminOps`.
- `hideRating({ratingId, hidden})` (admin): toggles rating
  visibility and recomputes the ratee aggregates over visible
  ratings. Rate tier `adminOps`.
- KYC ban gates: `requestAadhaarOtp` refuses banned accounts and
  active phone-hash bans; `verifyAadhaarOtp` refuses active
  fingerprint bans before the provider call. `placeBid` and
  `acceptBid` refuse banned callers.

Support, ops, metrics and referrals (commit 2, 2026-12-19,
`support.ts`, `opsAlerts.ts`, `metrics.ts`, `referrals.ts`):

- `createSupportTicket({category, subject, text, orderId?,
  listingId?})` creates the ticket plus its first message and
  returns the id for the photo upload step. Rate tier `support`
  (10/h). `replySupportTicket({ticketId, text?, photoUrl?})`,
  owner or admin; admin replies set `answered` and notify
  (`support_reply`), user replies set `open`. Photo URLs must sit
  under `supportMedia/{ticketId}/`. `closeSupportTicket({ticketId})`,
  owner or admin, idempotent.
- `opsAlertSweep` (hourly schedule) writes `adminAlerts` per the
  checks under `adminAlerts/{alertId}` above.
  `ackAdminAlert({alertId})` (admin) acknowledges one. Rate tier
  `adminOps`.
- `recomputeMetrics()` (admin) rebuilds `metricsCounters/global`
  from bounded scans and returns the counters plus a truncation
  flag. Rate tier `adminOps`.
- `getReferralInfo()` returns the caller's code (generated and
  claimed lazily), program state, invite counts, and cap
  progress (`referralRewardsEarned`, `referralRewardCap`,
  `referralCapReached`). `attributeReferral({code})` applies a
  code inside the 7-day first-login window with the self-referral
  and duplicate-identity guards. `submitPayoutUpi({payoutId,
  upiId, saveForReuse?})` readies the caller's payout unless the
  duplicate-UPI guard holds it. Rate tier `referrals` (30/h).
- `markReferralPayoutPaid({payoutId, utr})` and
  `rejectReferralPayout({payoutId, reason})` (admin) record the
  manual UPI transfer outcome and notify the owner. A payout
  held by the duplicate-UPI flag may be marked paid after review;
  a payout with no UPI ID cannot. Rate tier `adminOps`.
- `processReferralRewards` (hourly schedule) runs the reward
  sweep described under `referrals/{inviteeUid}` above,
  including the referrer cap.
- `listingPage` also serves referral landing pages at
  `/r/{code}` (canonical `https://trega.in/r/{code}`): the reward
  condition in plain words, a `trega://referral/{code}` app deep
  link, and the Play link. Unknown codes render the invalid-link
  variant with a 404.

Account (`trega_functions/src/account.ts`):

- `deleteAccount()`, wipes the caller's account completely: `users/{uid}`
  and all its subcollections, the user's listings (+ private details, media
  in Storage, bids on them), bids placed, orders as buyer or seller, reviews
  and ratings by/about the user, saved searches, `serialIndex` claims,
  reports filed, `kycVerifications/{uid}`, the user's
  `aadhaarIndex` claims (frees the Aadhaar for a future account), the avatar,
  and finally the Firebase Auth user. `bannedIdentities` records are kept
  on purpose, so a ban survives account deletion. No undo; the app
  confirms explicitly.

Shiprocket courier integration (`trega_functions/src/shiprocket.ts`):

- `onOrderPaid` (Firestore trigger on `orders/{orderId}` updates): when
  `paymentStatus` flips to `SUCCESS`, a standard order is held for
  parcel info (`shipmentStatus: "awaiting_parcel"` with a 12-hour
  `parcelDeadline`) and the seller is asked for the packed weight and
  box size; the shipment is created when the seller replies (see
  `submitParcelInfo`) or when the hourly `shipAwaitingParcels` sweep
  fires after the deadline. Express orders
  (`deliveryType: "express"`) get `shipmentStatus: "manual"` and are
  booked by hand via Shiprocket Quick so the order never ships twice,
  and the seller is still asked for parcel info since the team needs
  the weight for the Quick booking. Shipment steps: ensure the
  seller pickup location (versioned nickname, see
  `shiprocketPickups/{sellerUid}` above, so address changes reach
  Shiprocket), create an adhoc order
  (Shiprocket `order_id` is the Trega order doc id), pick a courier
  from the serviceability response (Blue Dart for Rs 10,000+ orders
  when available, else highest-rated with earliest ETD), assign an AWB
  (debits the Shiprocket wallet), request pickup. Resumable from the
  stored ids; failures land as `shipmentStatus: "failed"` on the order
  doc and never break payment. No-ops entirely until the Shiprocket
  secrets are set.
- `submitParcelInfo({orderId, weightKg, lengthCm, breadthCm, heightCm})`
  (seller-only callable, rate tier `parcelInfo`): the seller sends the
  packed parcel size after the sale, from the prompt on the order
  tracking view. Caps 0.1 to 50 kg and 1 to 200 cm per side are
  enforced; the fields are written on the order doc, and a standard
  order still awaiting parcel info ships at once. Express orders only
  record the fields.
- `shipAwaitingParcels` (hourly schedule): ships paid orders whose
  12-hour parcel hold expired without a seller reply, with category
  defaults. Single-field query on `shipmentStatus`, deadline filtered
  in code, at most 100 orders per run; no composite index needed.
- `retryShipment({orderId})` (admin-only callable, rate tier
  `shipmentRetry`): retries a failed shipment from the stored step, or
  force-books an order still awaiting parcel info (ships with category
  defaults when the seller never replied).
- `courierTracking` (HTTPS webhook, `x-api-key` token auth): Shiprocket
  tracking events move the order forward (pickup_scheduled, picked_up,
  in_transit, delivered, cancelled, returned; forward-only, terminal
  states stick) and refresh `trackingNote` / `etd`. Named
  `courierTracking` because Shiprocket rejects callback URLs containing
  `shiprocket`, `kartrocket`, `sr` or `kr`. Register the deployed URL
  plus the `SHIPROCKET_WEBHOOK_KEY` token in the Shiprocket panel.
- Secrets: `SHIPROCKET_API_EMAIL`, `SHIPROCKET_API_PASSWORD` (API user
  created in the panel with Buyer Details Access ALLOWED),
  `SHIPROCKET_WEBHOOK_KEY`. No sandbox exists: every call is live.
- Parcel weight/dimensions come from the order's own parcel fields
  (`weightKg`, `lengthCm`, `breadthCm`, `heightCm`), sent by the seller
  after the sale; then the listing's parcel fields (legacy, only on
  listings published while the sell flow captured them); category
  defaults in `FREIGHT_DEFAULTS` apply only when neither has usable
  parcel fields. Wrong weights cause Shiprocket weight discrepancy
  charges.

## Storage
`listingMedia/{listingId}/{filename}`, listing photos, the video
poster and the listing video. Seller-only writes (listing lookup in
`storage.rules`): images under 10 MB, MP4 or QuickTime video under
60 MB. The `validateUpload` trigger sniffs magic bytes and deletes
anything that is not a real image, or a real MP4/QuickTime under
`listingMedia/`.
`avatars/{uid}.jpg`, profile pictures.
`disputeEvidence/{orderId}/{filename}`, report evidence photos.
`supportMedia/{ticketId}/{filename}`, support ticket photos.
Ticket-owner writes (ticket lookup in `storage.rules`), images
under 10 MB, owner and admin reads; `validateUpload` sniffs the
magic bytes the same way as listing media.

## Composite indexes (`firestore.indexes.json`, deployed with `firebase deploy`)

- `listings`: `status` ASC + `createdAt` DESC (feed)
- `listings`: `status` ASC + `categoryId` ASC + `createdAt` DESC (category feed)
- `listings`: `sellerId` ASC + `createdAt` DESC (my listings)
- `bids`: `listingId` ASC + `createdAt` DESC (bids on a listing)
- `bids`: `buyerId` ASC + `createdAt` DESC (my bids)
- `bids`: `buyerId` ASC + `listingId` ASC (my offers on one listing, the listing detail action bar)
- `bids`: `sellerId` ASC + `createdAt` DESC (offers received)
- `orders`: `buyerId` ASC + `createdAt` DESC (my purchases)
- `orders`: `sellerId` ASC + `createdAt` DESC (my sales)
- `categories`: `active` ASC + `sortOrder` ASC

Feature build 2026-12-19 adds no composite indexes. The new queries
are single-field plus in-code filters: publish checks scan listings
by `createdAt` (newest 500) and seller listings by `sellerId`;
category stats reuse the `status + categoryId + createdAt` index
above; ratings read by `rateeUid` and sort in code; saved searches
match by `categoryId` (including explicit null); ban lookups query
`bannedIdentities` by `phoneHash`, `aadhaarFingerprint` or `uid`;
`serialIndex` is a doc-id lookup.

Commit 2 also adds no composite indexes: the ops sweep queries
orders by `shipmentStatus`, `status` or `paymentStatus` and
disputes by `status`, filtering ages in code; alert dedupe
queries `adminAlerts` by `dedupeKey`; the referral sweep queries
`referrals` by `status` (an `in` list on one field), orders by
`buyerId`, duplicate-identity lookups by `inviteePhoneHash`, and
the duplicate-UPI guard by `upiId`, all with in-code status
filters; `referralCodes` is a doc-id lookup; support tickets
list by `uid` client-side under the owner read rule.

