import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/material.dart';

import 'core/navigation/deep_link.dart';
import 'core/theme/app_theme.dart';
import 'features/auth/screens/onboarding_screen.dart';
import 'features/auth/screens/phone_auth_screen.dart';
import 'features/auth/screens/profile_setup_screen.dart';
import 'features/auth/screens/splash_screen.dart';
import 'features/auth/screens/update_required_screen.dart';
import 'features/bids/screens/bids_offers_screen.dart';
import 'features/checkout/screens/checkout_screen.dart';
import 'features/home/screens/home_screen.dart';
import 'features/listing_detail/screens/listing_detail_screen.dart';
import 'features/notifications/screens/notifications_screen.dart';
import 'features/orders/screens/dispute_screen.dart';
import 'features/orders/screens/order_tracking_screen.dart';
import 'features/orders/screens/orders_screen.dart';
import 'features/profile/screens/help_screen.dart';
import 'features/profile/screens/legal/legal_page_screen.dart';
import 'features/profile/screens/kyc_screen.dart';
import 'features/profile/screens/my_listings_screen.dart';
import 'features/profile/screens/profile_screen.dart';
import 'features/profile/screens/referral_screen.dart';
import 'features/support/screens/support_thread_screen.dart';
import 'features/profile/screens/saved_addresses_screen.dart';
import 'features/profile/screens/settings_screen.dart';
import 'features/search/screens/category_screen.dart';
import 'features/search/screens/search_screen.dart';
import 'features/sell/screens/sell_flow_screen.dart';

import 'features/wishlist/screens/wishlist_screen.dart';

/// Root widget: theme + named-route table.
///
/// Navigation is deliberately kept on [MaterialApp.onGenerateRoute] so deep
/// links (e.g. trega://listing/<id>) can be added later without restructuring.
/// TODO: migrate to go_router once deep-link requirements are finalised.
class TregaApp extends StatelessWidget {
  const TregaApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Trega',
      debugShowCheckedModeBanner: false,
      theme: buildTregaTheme(),
      navigatorKey: tregaNavigatorKey,
      initialRoute: SplashScreen.routeName,
      onGenerateRoute: _onGenerateRoute,
      // iOS keyboard norm: tapping outside a field dismisses
      // the keyboard. The translucent detector only wins the
      // tap when no child control claimed it, so buttons and
      // fields keep their own taps.
      builder: (context, child) => GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: () => FocusManager.instance.primaryFocus?.unfocus(),
        child: child,
      ),
    );
  }

  Route<dynamic>? _onGenerateRoute(RouteSettings settings) {
    WidgetBuilder builder;
    switch (settings.name) {
      case SplashScreen.routeName:
        builder = (_) => const SplashScreen();
      case UpdateRequiredScreen.routeName:
        builder = (_) => const UpdateRequiredScreen();
      case OnboardingScreen.routeName:
        builder = (_) => const OnboardingScreen();
      case PhoneAuthScreen.routeName:
        builder = (_) => const PhoneAuthScreen();
      case ProfileSetupScreen.routeName:
        builder = (_) => const ProfileSetupScreen();
      case HomeScreen.routeName:
        builder = (_) => const HomeScreen();
      case SearchScreen.routeName:
        builder = (_) => const SearchScreen();
      case CategoryScreen.routeName:
        final args = settings.arguments as CategoryArgs?;
        builder = (_) => CategoryScreen(args: args);
      case ListingDetailScreen.routeName:
        final args = settings.arguments;
        if (args is ListingDetailArgs) {
          builder = (_) => ListingDetailScreen(
                listingId: args.listingId,
                initialListing: args.initial,
              );
        } else {
          // Back-compat: older callers pass a raw listing id string.
          builder =
              (_) => ListingDetailScreen(listingId: args as String?);
        }
      case SellFlowScreen.routeName:
        // Modal-style flow: slides up like a sheet, slides back down on
        // pop. The multi-step sell flow feels like a focused task, not
        // just another page.
        // Native modal presentation: slides up on iOS like a
        // sheet task, keeps the fade-rise language on Android.
        return _TregaPageRoute(
          builder: (_) => const SellFlowScreen(),
          settings: settings,
          fullscreenDialog: true,
        );
      case BidsOffersScreen.routeName:
        final bidsArgs = settings.arguments as BidsOffersArgs?;
        builder = (_) => BidsOffersScreen(
              initialTab: bidsArgs?.initialTab ?? 0,
            );
      case CheckoutScreen.routeName:
        final checkoutArgs = settings.arguments as CheckoutArgs?;
        return _TregaPageRoute(
          builder: (_) =>
              CheckoutScreen(bidId: checkoutArgs?.bidId ?? ''),
          settings: settings,
          fullscreenDialog: true,
        );
      case OrdersScreen.routeName:
        builder = (_) => const OrdersScreen();
      case OrderTrackingScreen.routeName:
        final orderId = settings.arguments as String?;
        builder = (_) => OrderTrackingScreen(orderId: orderId);
      case DisputeScreen.routeName:
        final disputeOrderId = settings.arguments as String?;
        builder = (_) => DisputeScreen(orderId: disputeOrderId);
      case WishlistScreen.routeName:
        builder = (_) => const WishlistScreen();
      case NotificationsScreen.routeName:
        builder = (_) => const NotificationsScreen();
      case ProfileScreen.routeName:
        builder = (_) => const ProfileScreen();
      case MyListingsScreen.routeName:
        builder = (_) => const MyListingsScreen();
      case SettingsScreen.routeName:
        builder = (_) => const SettingsScreen();
      case HelpScreen.routeName:
        builder = (_) => const HelpScreen();
      case LegalPageScreen.routeName:
        final legalArgs = settings.arguments as LegalPageArgs?;
        builder = (_) =>
            LegalPageScreen(pageId: legalArgs?.pageId ?? 'privacy');
      case KycScreen.routeName:
        builder = (_) => const KycScreen();
      case SavedAddressesScreen.routeName:
        builder = (_) => const SavedAddressesScreen();
      case SupportThreadScreen.routeName:
        // Deep link target for support_reply notifications; the
        // ticket id rides as the route argument.
        final ticketId = settings.arguments as String?;
        builder = (_) => SupportThreadScreen(ticketId: ticketId ?? '');
      case ReferralScreen.routeName:
        builder = (_) => const ReferralScreen();
      default:
        builder = (_) => const SplashScreen();
    }
    return _TregaPageRoute(builder: builder, settings: settings);
  }
}

/// Trega's route: a [CupertinoPageRoute] so the native iOS edge-swipe-back
/// gesture works everywhere. On iOS the transition is the stock
/// [CupertinoPageTransition], because the interactive pop gesture only
/// tracks the finger correctly with the platform transition; a custom
/// fade would fight it. On Android the transition keeps our language
/// (a quick fade with a gentle 5% rise), where the swipe gesture is a
/// no-op and the system back button pops. Modal tasks (sell flow,
/// checkout) pass [fullscreenDialog] for the native iOS sheet-style
/// presentation.
class _TregaPageRoute<T> extends CupertinoPageRoute<T> {
  _TregaPageRoute({
    required super.builder,
    required super.settings,
    super.fullscreenDialog,
  });

  @override
  Duration get transitionDuration => const Duration(milliseconds: 300);

  @override
  Duration get reverseTransitionDuration =>
      const Duration(milliseconds: 220);

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      return CupertinoPageTransition(
        primaryRouteAnimation: animation,
        secondaryRouteAnimation: secondaryAnimation,
        linearTransition: false,
        child: child,
      );
    }
    final curved = CurvedAnimation(
      parent: animation,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    return FadeTransition(
      opacity: curved,
      child: SlideTransition(
        position: Tween<Offset>(
          begin: const Offset(0, 0.05),
          end: Offset.zero,
        ).animate(curved),
        child: child,
      ),
    );
  }
}
