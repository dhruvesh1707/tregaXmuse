import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:flutter/material.dart';

/// A single headed section inside a legal page.
class LegalSection {
  final String heading;
  final String body;

  const LegalSection(this.heading, this.body);
}

/// One legal page (Privacy Policy, Terms, …) rendered by
/// [LegalPageScreen].
class LegalPage {
  final String id;
  final String title;
  final String updated;
  final IconData icon;
  final List<LegalSection> sections;

  const LegalPage({
    required this.id,
    required this.title,
    required this.updated,
    required this.icon,
    required this.sections,
  });
}

/// The legal pages required for App Store / Play Store listings, shown
/// under the "Legal" section of the profile page.
const Map<String, LegalPage> legalPages = {
  'privacy': LegalPage(
    id: 'privacy',
    title: 'Privacy Policy',
    updated: 'December 2026',
    icon: PhosphorIconsRegular.shieldCheck,
    sections: [
      LegalSection(
        'Who we are',
        'Trega ("we", "us") operates trega.in and the Trega mobile app, a '
        'second hand marketplace where people in India buy and sell '
        'pre-owned gear. This policy explains what information we collect, '
        'how we use it, who we share it with, and the choices you have.',
      ),
      LegalSection(
        'Information we collect',
        'Account information: your name, phone number, email address if you '
        'add one, and profile photo.\n\n'
        'Seller verification: every seller verifies with an Aadhaar OTP '
        'before selling. Buyers do not verify with Aadhaar. Your Aadhaar '
        'number is transmitted to our KYC provider, BulkPe, only to run '
        'the OTP check, and is never stored on our servers. During the '
        'check the provider returns identity details to our server; we '
        'use the date of birth in that moment only to confirm you are '
        '18 or older, and we do not store it. We keep your name, the '
        'verification result, the time you consented, a note that you '
        'are 18 or older, and a one-way fingerprint so the same Aadhaar '
        'cannot verify two accounts. We do not store your date of '
        'birth, gender, or Aadhaar address.\n\n'
        'Listings and transactions: photos, product videos with sound, '
        'titles, descriptions, prices, and serial numbers where we ask '
        'for them. The full serial number is stored privately and used '
        'to spot duplicate listings; buyers see only the last 4 '
        'characters. We also store photo hashes used to spot duplicate '
        'listings, offers, bids, and order history.\n\n'
        'Location: when a seller sets a pickup point, we collect precise '
        'location with permission. The exact point is stored privately for '
        'the seller and our team, and is shared only with the courier '
        'partner for a booked pickup. Buyers see only city and approximate '
        'distance, never the exact point. When a buyer checks distance, '
        'the location is used on the device for that calculation. For '
        'Express eligibility, the location is sent to our server for that '
        'one calculation. In both cases the exact point is not stored. '
        'We also send your PIN code to the public India Post PIN code '
        'lookup service (api.postalpincode.in) to fill in city and '
        'state.\n\n'
        'Addresses and contact details for orders: pickup and delivery '
        'names, phone numbers, and addresses, shared with the courier '
        'partner so they can collect and deliver.\n\n'
        'Payments and payouts: payments are processed by Cashfree, and we '
        'never see or store your card details. Sellers add a payout UPI ID '
        'so we can pay them after a sale, and referral earners add a '
        'payout UPI ID when a reward becomes payable. We store those UPI '
        'IDs and payout records.\n\n'
        'Support and referrals: support tickets and photos you send us, '
        'dispute reports and evidence photos, ratings, saved searches, '
        'and referral records. Your recently viewed list is stored only '
        'on your device. Our servers keep a view record per listing to '
        'count views fairly and stop repeat counting.\n\n'
        'Safety data: reports you file about listings, ratings, or '
        'users, and your blocked users list. Your block list is used '
        'only to hide blocked sellers from you and to stop offers '
        'between blocked pairs. Blocked users are never told they '
        'were blocked, and no other user can see your list.\n\n'
        'Device and diagnostics: push notification tokens, app activity '
        'events such as listing created and offer made (recorded with '
        'category, listing, offer and order IDs, and coarse price and '
        'duration ranges, never your personal text such as names, phone '
        'numbers, addresses, or descriptions), and crash and performance '
        'reports, through Google Firebase.',
      ),
      LegalSection(
        'How we use your information',
        'To operate the marketplace: creating listings, placing offers, '
        'processing orders, booking courier pickup and delivery, and '
        'tracking orders. To verify sellers, prevent fraud and abuse, '
        'process payments and payouts, send notifications about your '
        'activity, answer support requests, and improve the app. '
        'Notifications about your offers, orders and deliveries follow '
        'the Order and offer updates setting in the app. Promotional '
        'notifications about Trega offers are sent only if you turn on '
        'Offers and promotions in Settings, and you can turn either '
        'kind off there at any time; every update also remains visible '
        'in your in-app notifications inbox. We do not use this data '
        'for advertising tracking across other apps or websites.',
      ),
      LegalSection(
        'Sharing your information',
        'We share data only with the providers needed to run Trega, and '
        'only the data each one needs: Google Firebase for hosting, '
        'database, notifications, analytics and crash reporting. Cashfree '
        'for payments. Shiprocket and its courier partners for pickup and '
        'delivery, who receive the names, phone numbers, and addresses '
        'for booked orders. BulkPe for seller Aadhaar OTP verification. '
        'The India Post PIN code lookup service receives only the PIN '
        'code you enter. '
        'We also disclose information when required by law. We never sell '
        'your personal data, and our providers are required to protect it '
        'to the same standard as this policy.',
      ),
      LegalSection(
        'Data retention and deletion',
        'We keep your account data while your account is active. You can '
        'delete your account and data in the app at any time: go to '
        'Settings, Danger zone, Delete account, and confirm. Deletion '
        'removes your sign-in account, profile and photo, listings and '
        'their photos and videos, bids and offers, ratings, saved '
        'searches, saved addresses, payout UPI IDs, support tickets and '
        'their photos, reports you filed, referral records and payout '
        'records, listing view records, notification tokens, and your '
        'seller verification record and Aadhaar fingerprint. Your '
        'recently viewed list is cleared from the device.\n\n'
        'Deletion is refused while money or an order still needs your '
        'account: an order in progress, a delivery inside its 72 hour '
        'support window, an open dispute, a seller payout or refund '
        'still to be settled, or a referral reward still to be paid. '
        'The app tells you, your account stays fully usable, and you '
        'can delete once those settle.\n\n'
        'Records of completed transactions are kept in anonymized form '
        'where tax, dispute, and fraud rules require it: your account '
        'link, delivery address, and payment session details are '
        'removed, and the amounts, dates, and courier and payment '
        'references stay. Disputes filed against you as a seller are '
        'anonymized the same way so the buyer keeps their record. If '
        'your account was banned, one-way hashes of your phone number '
        'and Aadhaar fingerprint are kept so a ban cannot be escaped by '
        'deleting and rejoining; the raw numbers are never kept. '
        'Providers such as Cashfree, Shiprocket, and BulkPe keep their '
        'own records under their own policies.',
      ),
      LegalSection(
        'Your rights',
        'You may access, correct or delete your personal information, and '
        'withdraw consent for optional processing, in the app or by '
        'contacting us. We respond to requests within 30 days.',
      ),
      LegalSection(
        "Children's privacy",
        'Trega is for users aged 18 and above. We do not knowingly collect '
        'data from children.',
      ),
      LegalSection(
        'Changes to this policy',
        'We may update this policy from time to time. Material changes '
        'will be notified in the app.',
      ),
      LegalSection(
        'Contact us',
        'For privacy questions or requests, reach us at contact@trega.in.',
      ),
    ],
  ),
  'terms': LegalPage(
    id: 'terms',
    title: 'Terms of Service',
    updated: 'December 2026',
    icon: PhosphorIconsRegular.handshake,
    sections: [
      LegalSection(
        'Eligibility',
        'You must be at least 18 years old and located in India to use '
        'Trega. By creating an account you confirm you meet these '
        'requirements.',
      ),
      LegalSection(
        'Your account',
        'You register with your phone number and are responsible for '
        'activity on your account. One person may hold one account, and one '
        'Aadhaar number may verify only one account.',
      ),
      LegalSection(
        'Listings',
        'You may list only items you own and are entitled to sell. Photos '
        'must be captured with your camera, and titles, descriptions, '
        'condition and price must be accurate and not misleading.',
      ),
      LegalSection(
        'Bids and offers',
        'Negotiation on Trega happens through structured bids and offers '
        'only, there is no buyer-seller chat. An accepted offer is a '
        'commitment: the buyer must complete payment within 24 hours and '
        'the seller must make the item available for the scheduled pickup.',
      ),
      LegalSection(
        'Payments',
        'Payments are processed securely through Cashfree (UPI, cards and '
        'netbanking) and are subject to Cashfree\'s terms in addition to '
        'these.',
      ),
      LegalSection(
        'Fees and payouts',
        'Checkout shows the full price breakdown before you pay: the '
        'item price, any buyer fee and its tax, and your share of the '
        'fixed delivery fee, which is split equally between buyer and '
        'seller. Fees can change over time; the breakdown at checkout '
        'and on your order is the one that applies to that order. The '
        'seller payout is the sale price minus any seller commission '
        'and its tax, the seller share of the delivery fee, and tax '
        'deducted at source where the law requires it. Payouts are '
        'sent to the seller payout UPI ID after the delivery support '
        'window ends, as long as no dispute is open.',
      ),
      LegalSection(
        'Pickup and delivery',
        'After payment, Trega books a courier partner to pick up the item '
        'from the seller and deliver it to the buyer, and both sides can '
        'track the order in the app. Both parties must be reachable and '
        'available at the scheduled slot; missed slots may lead to order '
        'cancellation.',
      ),
      LegalSection(
        'Prohibited items',
        'Stolen goods, counterfeit items, weapons, hazardous materials, '
        'and anything illegal under Indian law may not be listed. Such '
        'listings are removed and the account may be suspended.',
      ),
      LegalSection(
        'Community standards',
        'Trega has no tolerance for objectionable content or abusive '
        'behavior. Listings, photos, videos, and rating text must not be '
        'offensive, harassing, or misleading, and listings must not '
        'include phone numbers, payment IDs, links, or requests to pay '
        'outside Trega. Every listing passes automated checks before it '
        'goes live, and flagged listings are held for review by our '
        'team. You can report a listing, a seller, or a rating in the '
        'app, and you can block any user: blocking hides their '
        'listings from you and stops offers between you. We act on '
        'reports within 24 hours: content that breaks these terms is '
        'removed, and accounts that abuse other users are suspended or '
        'banned, including repeat offenders. By listing or rating, you '
        'confirm your content follows these standards.',
      ),
      LegalSection(
        'Fair use',
        'Do not move deals off the platform to evade verification or '
        'payments, scrape the marketplace, or abuse bids, reports or '
        'support channels.',
      ),
      LegalSection(
        'Suspension and termination',
        'We may suspend or terminate accounts for fraud, fake listings, '
        'abuse or repeated policy violations.',
      ),
      LegalSection(
        'Liability',
        'Trega provides the marketplace venue connecting buyers and '
        'sellers. Transactions are between users; please exercise your own '
        'diligence. To the extent permitted by law, our liability is '
        'limited to the value of the transaction in question.',
      ),
      LegalSection(
        'Deleting your account',
        'You can delete your account in the app at Settings, Danger '
        'zone, Delete account. Deletion is refused while an order, '
        'dispute, payout, refund, or referral reward still needs your '
        'account; it can complete once those settle. What deletion '
        'removes and what anonymized records stay is described in the '
        'Privacy Policy.',
      ),
      LegalSection(
        'Governing law',
        'These terms are governed by the laws of India.',
      ),
    ],
  ),
  'refund': LegalPage(
    id: 'refund',
    title: 'Refund & Cancellation Policy',
    updated: 'December 2026',
    icon: PhosphorIconsRegular.wallet,
    sections: [
      LegalSection(
        'Cancelling a bid',
        'You may withdraw your bid any time before the seller accepts it, '
        'from the Bids & Offers screen.',
      ),
      LegalSection(
        'After an offer is accepted',
        'The buyer must complete payment within 24 hours of acceptance. If '
        'payment is not completed in time, the deal may be cancelled and '
        'the seller is free to accept another offer.',
      ),
      LegalSection(
        'After payment',
        'Once payment succeeds the order is confirmed and pickup is '
        'scheduled. Refunds are issued when the seller cancels the order, '
        'the item is materially not as described in the listing, or pickup '
        'or delivery fails through no fault of the buyer.',
      ),
      LegalSection(
        'How to request a refund',
        'Raise the issue through Help & Support within 72 hours of delivery '
        '(or of the failed pickup/delivery). Include your order ID and '
        'photos if the item is not as described.',
      ),
      LegalSection(
        'Refund timelines',
        'Approved refunds are returned to the original payment method '
        'within 5 to 7 business days through our payment partner, Cashfree. '
        'Bank processing times may vary.',
      ),
      LegalSection(
        'What is not refundable',
        'Change of mind after a successful delivery where the item matches '
        'its listing description does not qualify for a refund, please bid '
        'carefully.',
      ),
    ],
  ),
  'about': LegalPage(
    id: 'about',
    title: 'About Trega',
    updated: 'December 2026',
    icon: PhosphorIconsRegular.info,
    sections: [
      LegalSection(
        'What is Trega?',
        'Trega is India\'s community marketplace for pre-owned gear, '
        'gaming, mobiles, laptops, cameras, music equipment and more. Great '
        'gear deserves a second life, and great deals deserve trust.',
      ),
      LegalSection(
        'How it works',
        'Snap your item with your camera, record a short video of it '
        'working, and list it in minutes. Buyers place structured offers, '
        'you accept the best one, the buyer pays securely, and a courier '
        'partner picks the item up from your doorstep and delivers it to '
        'the buyer, with tracking in the app.',
      ),
      LegalSection(
        'Built on trust',
        'Every seller is Aadhaar-verified, payments run through '
        'Cashfree\'s secure gateway, listings pass automated checks with '
        'flagged listings reviewed by our team, so you can trade '
        'pre-owned with confidence.',
      ),
    ],
  ),
  'contact': LegalPage(
    id: 'contact',
    title: 'Contact Us',
    updated: 'December 2026',
    icon: PhosphorIconsRegular.envelope,
    sections: [
      LegalSection(
        'Support',
        'Questions about an order, a payment, verification or anything else? '
        'Write to contact@trega.in and we\'ll get back to you within 2 '
        'business days.',
      ),
      LegalSection(
        'Refunds and disputes',
        'For refund requests or disputes, raise the issue through Help & '
        'Support in the app within 72 hours of delivery (or of the failed '
        'pickup/delivery), and include your order ID.',
      ),
      LegalSection(
        'Privacy requests',
        'For access, correction or deletion of your personal data, write to '
        'contact@trega.in with the subject "Privacy request". We respond '
        'within 30 days.',
      ),
      LegalSection(
        'Feedback',
        'Ideas to make Trega better are always welcome at contact@trega.in.',
      ),
    ],
  ),
};
