/**
 * Server-side text filtering for user generated content (Guideline 1.2).
 *
 * This module is the single maintained blocklist for Trega. It scans
 * listing text (title, description, spec values), rating text, and
 * support messages for four categories:
 *
 * - profanity: abusive words in English and common Hinglish
 *   transliterations, plus a small set of Devanagari terms.
 * - prohibited_item: weapons, drugs, tobacco and vape products,
 *   alcohol, and counterfeit bait wording.
 * - contact_info: phone numbers, UPI ids, email addresses, links,
 *   and social or chat handles that move a deal off platform.
 * - off_platform: payment bait that asks the other side to pay
 *   outside Trega (direct transfer, advance payment, cash on
 *   delivery, outside the app).
 *
 * Routing rule: a match NEVER auto-rejects a listing. Listings route
 * to pending with the content_filter flag for human review, because
 * false positives on brand and model names are real (a massage gun
 * is not a weapon). Ratings are short and optional, so a match
 * refuses the rating with a reword message. Support messages are
 * only flagged for admin attention, support access is never refused.
 *
 * Privacy rule: scan results carry categories, fields, and counts
 * only. Matched terms are never stored on the listing, so a phone
 * number pasted into a description is not republished into the
 * review flag details. Admins read the listing text itself.
 *
 * Maintenance: extend the lists below when reports show a miss.
 * Keep entries lowercase. Single words match whole normalized
 * tokens; multi-word entries match the normalized phrase. Add an
 * exclusion phrase instead of removing a word when a legitimate
 * product phrase collides (see GUN_EXCLUSIONS).
 */

export type ContentCategory =
  | "profanity"
  | "prohibited_item"
  | "contact_info"
  | "off_platform";

export interface ContentScanResult {
  flagged: boolean;
  /** Categories that matched, in a stable order. */
  categories: ContentCategory[];
  /** Total matches across all categories (capped per category). */
  matchCount: number;
}

export interface ListingContentScan {
  flagged: boolean;
  categories: ContentCategory[];
  /** Categories matched per field: title, description, specs. */
  fields: Record<string, ContentCategory[]>;
  matchCount: number;
}

const CATEGORY_ORDER: ContentCategory[] = [
  "prohibited_item",
  "contact_info",
  "off_platform",
  "profanity",
];

/** Per category match cap, so a keyword stuffed listing cannot
 * inflate matchCount without bound. */
const MAX_MATCHES_PER_CATEGORY = 10;

// ------------------------------------------------------------ word lists --

/** Abusive words, English. Whole token match after normalization. */
const PROFANITY_EN: readonly string[] = [
  "fuck",
  "fucker",
  "fucking",
  "motherfucker",
  "shit",
  "shitty",
  "bitch",
  "bastard",
  "asshole",
  "dickhead",
  "pussy",
  "cunt",
  "whore",
  "slut",
  "nigger",
  "nigga",
  "faggot",
  "retard",
  "dumbass",
  "jackass",
  "bullshit",
  "wanker",
  "prick",
  "twat",
  "cock",
  "dick",
  "boobs",
  "tits",
  "porn",
  "porno",
  "xxx",
  "sex",
  "sexy",
  "nude",
  "nudes",
  "escort",
  "escorts",
];

/**
 * Abusive words, Hinglish transliterations as typed in India.
 * Whole token match after normalization. "sala" is left out on
 * purpose: it is also a common family word and a name fragment,
 * and the longer insult forms below cover the abusive use.
 */
const PROFANITY_HINGLISH: readonly string[] = [
  "madarchod",
  "maderchod",
  "bhenchod",
  "behenchod",
  "bhenchd",
  "chutiya",
  "chutiye",
  "chutiyapa",
  "gandu",
  "gaandu",
  "gand",
  "harami",
  "haramkhor",
  "kamina",
  "kamine",
  "randi",
  "bhosdike",
  "bhosdi",
  "bhosda",
  "lund",
  "lavda",
  "lawda",
  "lauda",
  "saala",
  "saale",
  "kutta",
  "kutti",
  "kutte",
  "kaminey",
  "ullu",
  "bewakoof",
  "nalayak",
  "jhaant",
  "tatti",
  "haggu",
  "chod",
  "chodu",
  "gaand",
  "bhadwa",
  "bhadwe",
  "rakhail",
];

/** Abusive words in Devanagari script. */
const PROFANITY_DEVANAGARI: readonly string[] = [
  "मादरचोद",
  "भेनचोद",
  "चूतिया",
  "गांडू",
  "हरामी",
  "रंडी",
  "भोसड़ी",
  "कुत्ता",
  "कमीना",
  "साला",
];

/** Prohibited item words. Whole token match after normalization. */
const PROHIBITED_WORDS: readonly string[] = [
  // Weapons and ammunition.
  "pistol",
  "revolver",
  "rifle",
  "shotgun",
  "handgun",
  "firearm",
  "firearms",
  "ammunition",
  "bullets",
  "bullet",
  "grenade",
  "explosive",
  "explosives",
  "dynamite",
  "detonator",
  "silencer",
  "katana",
  "dagger",
  "machete",
  // Drugs.
  "cannabis",
  "marijuana",
  "ganja",
  "charas",
  "hashish",
  "cocaine",
  "heroin",
  "meth",
  "mdma",
  "ecstasy",
  "opium",
  "afeem",
  "bhang",
  "weed",
  "drugs",
  "narcotics",
  // Tobacco and vape.
  "cigarette",
  "cigarettes",
  "tobacco",
  "nicotine",
  "vape",
  "vapes",
  "vaping",
  "hookah",
  "gutka",
  "khaini",
  "zarda",
  // Alcohol.
  "whisky",
  "whiskey",
  "vodka",
  "liquor",
  "alcohol",
  "beer",
  "wine",
  "rum",
  "tequila",
  "champagne",
  "brandy",
  // Counterfeit bait. Bare "aaa" is not listed: AAA is a battery
  // size. The "aaa quality" phrase below covers the counterfeit use.
  "counterfeit",
  "replica",
  "clone",
];

/** Prohibited item phrases. Matched on the normalized phrase. */
const PROHIBITED_PHRASES: readonly string[] = [
  "air gun",
  "airgun",
  "bb gun",
  "pellet gun",
  "toy gun real",
  "desi katta",
  "katta pistol",
  "e cigarette",
  "e-cigarette",
  "vape pen",
  "first copy",
  "master copy",
  "super clone",
  "1 1 copy",
  "1:1 copy",
  "aaa quality",
  "premium copy",
  "copy watch",
  "fake rolex",
  "fake iphone",
  "fake samsung",
  "stolen phone",
  "stolen bike",
  "stolen laptop",
  "without bill stolen",
  "imei changed",
  "imei change",
  "frp bypass",
  "icloud bypass",
  "activation lock bypass",
];

/**
 * Legitimate product phrases that contain the token "gun". When one
 * of these phrases is present, the bare "gun" token alone does not
 * flag the listing. Weapon words like pistol still flag.
 */
const GUN_EXCLUSIONS: readonly string[] = [
  "massage gun",
  "glue gun",
  "heat gun",
  "hot glue gun",
  "nerf gun",
  "water gun",
  "toy gun",
  "staple gun",
  "spray gun",
  "paint gun",
  "soldering gun",
  "caulking gun",
  "grease gun",
  "tattoo gun",
];

/** Off-platform payment bait phrases. */
const OFF_PLATFORM_PHRASES: readonly string[] = [
  "pay directly",
  "direct payment",
  "pay me directly",
  "advance payment",
  "pay in advance",
  "token amount",
  "booking amount",
  "outside trega",
  "outside the app",
  "outside app",
  "cash on delivery",
  "cod available",
  "bank transfer",
  "direct transfer",
  "neft",
  "imps",
  "rtgs",
  "gpay",
  "google pay",
  "phonepe",
  "phone pe",
  "paytm karo",
  "paytm number",
  "upi id",
  "upi number",
  "upi payment",
  "pay via upi",
  "send on upi",
  "payment outside",
  "deal outside",
  "no trega fee",
  "avoid trega",
  "skip trega",
];

/** Contact bait phrases. */
const CONTACT_PHRASES: readonly string[] = [
  "whatsapp",
  "whats app",
  "telegram",
  "snapchat",
  "dm me",
  "message me",
  "call me",
  "contact me",
  "reach me",
  "chat with me",
  "ping me",
  "text me",
  "my number",
  "phone number",
  "mobile number",
  "contact number",
  "call on",
  "whatsapp me",
  "insta id",
  "instagram id",
  "my insta",
  "follow me on",
];

// ---------------------------------------------------------- normalization --

/** Leetspeak substitutions applied before token matching. */
const LEET: Record<string, string> = {
  "0": "o",
  "1": "i",
  "3": "e",
  "4": "a",
  "5": "s",
  "7": "t",
  "@": "a",
  "$": "s",
};

/**
 * Normalizes text for word matching: lowercase, leetspeak folded,
 * every run of non letter or digit characters becomes one space,
 * and letter runs of 3 or more collapse to 2 (so "fuuuck" and
 * "fuck" meet, while "hello" keeps its double letter shape for
 * phrase matching). Devanagari letters survive: the character
 * class is Unicode letters and digits.
 */
export function normalizeForFilter(text: string): string {
  const lowered = text.toLowerCase();
  let leeted = "";
  for (const ch of lowered) leeted += LEET[ch] ?? ch;
  const spaced = leeted.replace(/[^\p{L}\p{N}]+/gu, " ");
  const collapsed = spaced.replace(/(\p{L})\1{2,}/gu, "$1$1");
  return collapsed.trim().replace(/\s+/g, " ");
}

function tokensOf(normalized: string): string[] {
  if (!normalized) return [];
  return normalized.split(" ").filter((t) => t.length > 0);
}

/** Token variants checked against the word lists: the token itself,
 * the token with a trailing plural s removed, and the token with
 * doubled letters collapsed to one (catches "fuuuck" style padding
 * that survives the 3-plus collapse). */
function tokenVariants(token: string): string[] {
  const variants = new Set<string>([token]);
  if (token.length > 3 && token.endsWith("s")) {
    variants.add(token.slice(0, -1));
  }
  variants.add(token.replace(/(\p{L})\1+/gu, "$1"));
  return [...variants];
}

function countWordMatches(
  tokens: string[],
  words: ReadonlySet<string>
): number {
  let count = 0;
  for (const token of tokens) {
    for (const variant of tokenVariants(token)) {
      if (words.has(variant)) {
        count++;
        break;
      }
    }
    if (count >= MAX_MATCHES_PER_CATEGORY) break;
  }
  return count;
}

function countPhraseMatches(
  normalized: string,
  phrases: readonly string[]
): number {
  if (!normalized) return 0;
  const padded = ` ${normalized} `;
  let count = 0;
  for (const phrase of phrases) {
    const p = normalizeForFilter(phrase);
    if (p && padded.includes(` ${p} `)) {
      count++;
      if (count >= MAX_MATCHES_PER_CATEGORY) break;
    }
  }
  return count;
}

// ------------------------------------------------------- contact patterns --

/**
 * Finds Indian mobile numbers in raw text, including numbers typed
 * with spaces, dashes, or dots between digits and numbers split
 * across groups ("98765 43210"). A digit run counts when its digits
 * form a 10 digit mobile starting 6 to 9, an 11 digit run starting
 * with 0, or a 12 digit run starting with 91. Short runs like
 * prices, years, and model numbers never reach 10 digits, so they
 * stay clean. Serial numbers in specs can reach 10 digits; a serial
 * that happens to look like a mobile routes the listing to review,
 * where an admin clears it. That is the safe direction.
 */
function hasIndianMobile(raw: string): boolean {
  const runs = raw.match(/\d[\d\s.\-]{6,}\d/g) ?? [];
  for (const run of runs) {
    const digits = run.replace(/\D/g, "");
    if (digits.length === 10 && /^[6-9]/.test(digits)) return true;
    if (digits.length === 11 && /^0[6-9]/.test(digits)) return true;
    if (digits.length === 12 && /^91[6-9]/.test(digits)) return true;
    if (digits.length === 13 && /^091[6-9]/.test(digits)) return true;
  }
  // Plain contiguous forms the run scanner can miss at string edges.
  if (/(?:\+?91[\s\-]?|0)?[6-9]\d{9}\b/.test(raw)) return true;
  return false;
}

/** UPI id handles in wide use in India. The generic handle check
 * below also catches newer handles. */
const UPI_HANDLE_RE =
  /[a-z0-9][a-z0-9._\-]{1,}@(okhdfcbank|okicici|oksbi|okaxis|okbizaxis|ybl|paytm|upi|apl|axl|ibl|hdfcbank|icici|sbi|axisbank|kotak|pnb|barodampay|mahb|federal|idfcbank|indus|kbl|kvb|uco|unionbank|yesbank|rbl|dbs|hsbc|scb|citi|amex|payzapp|freecharge|mobikwik|amazonpay|gpay|phonepe)\b/i;

const EMAIL_RE = /[a-z0-9._%+\-]+@[a-z0-9.\-]+\.[a-z]{2,}/i;

/** Generic UPI shape for handles newer than the list above: a
 * name, an @, and a short handle with no dot. Emails carry a dot
 * and match EMAIL_RE instead; both share the contact_info
 * category, so overlap is harmless. */
const UPI_GENERIC_RE = /[a-z0-9][a-z0-9._\-]*@[a-z][a-z0-9]{2,15}\b/i;

/** Link patterns. Trega's own domains are excluded so a seller
 * naming the marketplace is never flagged for it. */
function hasExternalLink(raw: string): boolean {
  const lower = raw.toLowerCase();
  if (/(https?:\/\/|www\.)/.test(lower)) {
    const withoutTrega = lower
      .replace(/https?:\/\/(www\.)?(listings\.)?trega\.in\S*/g, " ")
      .replace(/www\.(listings\.)?trega\.in\S*/g, " ");
    if (/(https?:\/\/|www\.)/.test(withoutTrega)) return true;
  }
  if (/\b(wa\.me|t\.me|bit\.ly|tinyurl\.com|rb\.gy|shorturl\.at)\b/.test(lower)) {
    return true;
  }
  // Bare domains like example.com or shop.in in listing text are
  // almost always an off-platform pointer. File extensions and
  // version strings are excluded by requiring a known web suffix
  // and a letter before the dot.
  const domain = lower.match(
    /\b[a-z][a-z0-9\-]{1,}\.(com|in|net|org|io|me|link|site|online|store|shop|xyz)\b/g
  );
  if (domain) {
    for (const d of domain) {
      if (d === "trega.in" || d.endsWith(".trega.in")) continue;
      return true;
    }
  }
  return false;
}

/** Social handle bait: an @handle that is not part of an email or
 * UPI id (those are caught by their own patterns and share the
 * contact_info category anyway). */
function hasSocialHandle(raw: string): boolean {
  return /(^|\s)@[a-z0-9_.]{3,}/i.test(raw);
}

function countContactMatches(raw: string, normalized: string): number {
  let count = 0;
  if (hasIndianMobile(raw)) count++;
  if (UPI_HANDLE_RE.test(raw) || UPI_GENERIC_RE.test(raw)) count++;
  if (EMAIL_RE.test(raw)) count++;
  if (hasExternalLink(raw)) count++;
  if (hasSocialHandle(raw)) count++;
  count += countPhraseMatches(normalized, CONTACT_PHRASES);
  return Math.min(count, MAX_MATCHES_PER_CATEGORY);
}

// ------------------------------------------------------------------ scan --

const PROFANITY_SET: ReadonlySet<string> = new Set([
  ...PROFANITY_EN,
  ...PROFANITY_HINGLISH,
  ...PROFANITY_DEVANAGARI,
]);

const PROHIBITED_SET: ReadonlySet<string> = new Set(PROHIBITED_WORDS);

/**
 * Scans one text value. Pure and synchronous: callers run it inside
 * gatherCheckData, rating submission, and support writes without
 * extra reads.
 */
export function scanText(text: string): ContentScanResult {
  const raw = typeof text === "string" ? text : "";
  const normalized = normalizeForFilter(raw);
  const tokens = tokensOf(normalized);

  let profanity = countWordMatches(tokens, PROFANITY_SET);

  let prohibited = countWordMatches(tokens, PROHIBITED_SET);
  prohibited += countPhraseMatches(normalized, PROHIBITED_PHRASES);
  // Bare "gun" flags only outside the legitimate product phrases.
  if (tokens.includes("gun")) {
    const excluded = GUN_EXCLUSIONS.some((p) =>
      ` ${normalized} `.includes(` ${normalizeForFilter(p)} `)
    );
    if (!excluded) prohibited++;
  }
  prohibited = Math.min(prohibited, MAX_MATCHES_PER_CATEGORY);

  const contact = countContactMatches(raw, normalized);
  const offPlatform = Math.min(
    countPhraseMatches(normalized, OFF_PLATFORM_PHRASES),
    MAX_MATCHES_PER_CATEGORY
  );

  const counts: Record<ContentCategory, number> = {
    profanity,
    prohibited_item: prohibited,
    contact_info: contact,
    off_platform: offPlatform,
  };
  const categories = CATEGORY_ORDER.filter((c) => counts[c] > 0);
  const matchCount = categories.reduce((sum, c) => sum + counts[c], 0);
  return { flagged: categories.length > 0, categories, matchCount };
}

/**
 * Scans the seller written fields of a listing: title, description,
 * and every spec value. Spec keys are category question labels from
 * the app, so only values are scanned.
 */
export function scanListingText(listing: {
  title?: unknown;
  description?: unknown;
  specs?: unknown;
}): ListingContentScan {
  const fields: Record<string, ContentCategory[]> = {};
  const all = new Set<ContentCategory>();
  let matchCount = 0;

  const scanField = (name: string, value: unknown): void => {
    if (typeof value !== "string" || value.trim() === "") return;
    const result = scanText(value);
    if (!result.flagged) return;
    fields[name] = result.categories;
    for (const c of result.categories) all.add(c);
    matchCount += result.matchCount;
  };

  scanField("title", listing.title);
  scanField("description", listing.description);
  const specs = listing.specs;
  if (specs && typeof specs === "object" && !Array.isArray(specs)) {
    for (const value of Object.values(specs as Record<string, unknown>)) {
      scanField("specs", value);
    }
  }

  const categories = CATEGORY_ORDER.filter((c) => all.has(c));
  return {
    flagged: categories.length > 0,
    categories,
    fields,
    matchCount,
  };
}

/**
 * Seller visible explanation for a content_filter hold. Names the
 * rule that matched without quoting the matched text back.
 */
export function contentFilterSellerMessage(
  categories: readonly ContentCategory[]
): string {
  const parts: string[] = [];
  if (categories.includes("contact_info")) {
    parts.push("phone numbers, payment ids, links, or chat handles");
  }
  if (categories.includes("off_platform")) {
    parts.push("requests to pay outside Trega");
  }
  if (categories.includes("prohibited_item")) {
    parts.push("items that cannot be sold on Trega");
  }
  if (categories.includes("profanity")) {
    parts.push("offensive language");
  }
  const what = parts.length > 0 ? parts.join(", ") : "text that needs a check";
  return (
    `Our automated check flagged this listing for ${what}. ` +
    "Listings cannot include those. Our team will review the listing, " +
    "and you can edit the text to remove them."
  );
}
