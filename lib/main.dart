import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:sign_in_with_apple/sign_in_with_apple.dart';
import 'package:share_plus/share_plus.dart';

// ---------------------------------------------------------------------------
// Configuration
// ---------------------------------------------------------------------------

final String kLiveUrl = kDebugMode
    ? 'http://127.0.0.1:8787'
    : 'https://aramabul.com';
const String kDeepLinkHost = 'aramabul.com';
const String kDeepLinkHostWww = 'www.aramabul.com';
const String kGoogleIosClientId =
    '849707147159-r27vvc6qoqsu66r8gh6mkc2d56b4ls1u.apps.googleusercontent.com';
const String kGoogleServerClientId =
    '849707147159-94nfppfamm7p9qs7ipef6v62hink6776.apps.googleusercontent.com';

const String kAppVersion = '1.2.16';
const String kAppBuildNumber = '70';
const String kAppWebCacheVersion = '20261218-elegant-footer-02';
const String kSelectionsPath = '/yeme-icme-seckileri';
const String kSelectionsScrollStorageKey =
    'aramabul_yeme_icme_selections_scroll_y';
const String kInitialPathOverride = String.fromEnvironment(
  'ARAMABUL_INITIAL_PATH',
);

const Color kAppBackgroundColor = Colors.white;
const Color kAppProgressColor = Color(0xFFE30A17);

const String _kNativeUsersKey = 'native_auth_users';
const String _kAuthSessionKey = 'aramabul.auth.session.v1';
const String _kAuthUsersKey = 'aramabul.auth.users.v1';
const String _kLegacyAuthNameKey = 'auth_user_name';
const String _kLegacyAuthEmailKey = 'auth_user_email';

@visibleForTesting
bool isSelectionsPath(String path) {
  return path.endsWith(kSelectionsPath) ||
      path.endsWith('$kSelectionsPath.html');
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const AramaBulApp());
}

class AramaBulApp extends StatelessWidget {
  const AramaBulApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'AramaBul',
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF094174)),
        scaffoldBackgroundColor: const Color(0xFF094174),
        hoverColor: const Color(0xFFe8f4fd),
        splashColor: const Color(0xFFd0e8f9),
        highlightColor: const Color(0xFFe8f4fd),
        textTheme: GoogleFonts.plusJakartaSansTextTheme(
          ThemeData.dark().textTheme,
        ),
      ),
      home: const HomeWebViewPage(initialPath: kInitialPathOverride),
    );
  }
}

class HomeWebViewPage extends StatefulWidget {
  final String? initialPath;

  const HomeWebViewPage({super.key, this.initialPath});

  @override
  State<HomeWebViewPage> createState() => _HomeWebViewPageState();
}

class _HomeWebViewPageState extends State<HomeWebViewPage> {
  late final WebViewController _controller;
  late final StreamSubscription<List<ConnectivityResult>> _connectivitySub;

  bool _isLoading = true;
  int _progress = 0;
  String? _lastError;
  bool _hasLoadedAtLeastOnce = false;
  bool _isPageTransitioning = false;
  bool _isOffline = false;
  bool _googleInitialized = false;
  Future<void>? _googleInitialization;
  bool _socialSignInInProgress = false;
  String? _activeSocialProvider;
  Timer? _loadingWatchdog;
  Timer? _nearbyLocationFallback;
  int _lastLoggedProgressBucket = -1;
  DateTime? _suppressExternalMapsUntil;
  String _currentPath = '/';
  bool _isNearbyPage = false;
  bool _showNativeFavorites = false;
  bool _showSelectionsSummaryOnNextLoad = false;

  @override
  void initState() {
    super.initState();
    SystemChrome.setSystemUIOverlayStyle(
      const SystemUiOverlayStyle(
        statusBarColor: kAppBackgroundColor,
        statusBarIconBrightness: Brightness.dark,
        statusBarBrightness: Brightness.light,
      ),
    );
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setUserAgent(
        'Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 AramaBulIOS',
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: _onNavigationRequest,
          onPageStarted: (url) {
            debugPrint('[HomeWebView] page started: $url');
            final nextPath = _pathFromUrl(url);
            final isNearbyPage = _isNearbyUrl(url);
            if (!mounted) return;
            setState(() {
              _isLoading = true;
              _lastError = null;
              _isPageTransitioning = true;
              _currentPath = nextPath;
              _isNearbyPage = isNearbyPage;
              _showNativeFavorites = false;
            });
            _startLoadingWatchdog('page started');
          },
          onPageFinished: (url) {
            if (!mounted) return;
            _loadingWatchdog?.cancel();
            _injectAppBridge();
            _injectAppVisualOverrides();
            final finishedPath = _pathFromUrl(url);
            if (_showSelectionsSummaryOnNextLoad &&
                isSelectionsPath(finishedPath)) {
              _showSelectionsSummaryOnNextLoad = false;
              unawaited(_revealSelectionsSummaryAtTop());
            }
            _controller.currentUrl().then((currentUrl) {
              debugPrint('[HomeWebView] page finished: $currentUrl');
              final nextPath = _pathFromUrl(currentUrl);
              final isNearbyPage = _isNearbyUrl(currentUrl);
              if (mounted) {
                setState(() {
                  _currentPath = nextPath;
                  _isNearbyPage = isNearbyPage;
                });
              }
            });
            Future.delayed(const Duration(milliseconds: 150), () {
              if (!mounted) return;
              setState(() {
                _isLoading = false;
                _lastError = null;
                _hasLoadedAtLeastOnce = true;
                _isPageTransitioning = false;
                _isOffline = false;
              });
            });
          },
          onProgress: (value) {
            if (!mounted) return;
            final bucket = value ~/ 25;
            if (bucket != _lastLoggedProgressBucket || value == 100) {
              _lastLoggedProgressBucket = bucket;
              debugPrint('[HomeWebView] progress: $value');
            }
            setState(() => _progress = value);
          },
          onWebResourceError: (error) {
            if (error.isForMainFrame != true) return;
            debugPrint(
              '[HomeWebView] main frame error: '
              '${error.errorCode} ${error.errorType} ${error.description}',
            );
            if (!mounted) return;
            _loadingWatchdog?.cancel();
            setState(() {
              _lastError = error.description;
              _isLoading = false;
              _isPageTransitioning = false;
              _isOffline = true;
            });
          },
        ),
      );

    _setupJsBridge();
    _startConnectivityWatch();
    unawaited(
      _initGoogleSignIn().catchError((Object error) {
        debugPrint('[GoogleSignIn] Warm-up failed: $error');
      }),
    );
    unawaited(_bootstrapInitialPage());
  }

  Future<void> _bootstrapInitialPage() async {
    await _prepareWebViewForFreshLiveAssets();
    await _loadInitialPage();
  }

  Future<void> _prepareWebViewForFreshLiveAssets() async {
    try {
      await _controller.clearCache();
    } catch (error) {
      debugPrint('[HomeWebView] cache clear skipped: $error');
    }
  }

  Future<void> _initGoogleSignIn() {
    if (_googleInitialized) return Future<void>.value();
    return _googleInitialization ??= _initializeGoogleSignIn();
  }

  Future<void> _initializeGoogleSignIn() async {
    try {
      await GoogleSignIn.instance.initialize(
        clientId: kGoogleIosClientId,
        serverClientId: kGoogleServerClientId,
      );
      _googleInitialized = true;
    } catch (error) {
      _googleInitialization = null;
      debugPrint('[GoogleSignIn] Init failed: $error');
      rethrow;
    }
  }

  void _startConnectivityWatch() {
    _connectivitySub = Connectivity().onConnectivityChanged.listen((results) {
      final offline = results.every((r) => r == ConnectivityResult.none);
      if (!mounted) return;
      final shouldRecover = !offline && (_isOffline || _lastError != null);
      setState(() => _isOffline = offline);
      if (shouldRecover) {
        _loadLivePage();
      }
    });
  }

  Future<bool> _checkConnectivity() async {
    final results = await Connectivity().checkConnectivity();
    return results.any((r) => r != ConnectivityResult.none);
  }

  Future<void> _loadInitialPage() async {
    try {
      final online = await _checkConnectivity();
      if (online) {
        await _loadLivePage();
      } else {
        _showOfflineState();
      }
    } catch (error) {
      _showOfflineState(error.toString());
    }
  }

  Future<void> _loadLivePage([String? path]) async {
    if (!mounted) return;
    debugPrint(
      '[HomeWebView] load live page path: ${path ?? widget.initialPath ?? '/'}',
    );
    setState(() {
      _isLoading = true;
      _isPageTransitioning = true;
      _lastError = null;
      _isOffline = false;
      _showNativeFavorites = false;
    });
    final requestedPath = path ?? widget.initialPath ?? '';
    final rawUrl = requestedPath.isNotEmpty
        ? '$kLiveUrl$requestedPath'
        : kLiveUrl;
    final uri = Uri.parse(rawUrl);
    final url = uri.replace(
      queryParameters: {
        ...uri.queryParameters,
        'appCache': kAppWebCacheVersion,
      },
    );
    _startLoadingWatchdog('load live page');
    await _controller.loadRequest(url);
  }

  String _pathFromUrl(String? rawUrl) {
    final uri = Uri.tryParse(rawUrl ?? '');
    final path = uri?.path.trim();
    if (path == null || path.isEmpty || path == '/') return '/';
    return path;
  }

  bool _isNearbyUrl(String? rawUrl) {
    final uri = Uri.tryParse(rawUrl ?? '');
    return (uri?.path.endsWith('/yeme-icme.html') ?? false) &&
        uri?.queryParameters['nearby'] == '1';
  }

  int _selectedNativeNavIndex() {
    if (_showNativeFavorites) return 1;
    if (_currentPath.endsWith('/favorites.html')) return 1;
    if (_currentPath.endsWith('/yeme-icme.html') && _isNearbyPage) return 2;
    if (isSelectionsPath(_currentPath)) {
      return 3;
    }
    if (_currentPath.endsWith('/profile.html') ||
        _currentPath.contains('-settings.html')) {
      return 4;
    }
    return 0;
  }

  Future<void> _openNativeNavIndex(int index) async {
    switch (index) {
      case 0:
        _nearbyLocationFallback?.cancel();
        setState(() => _showNativeFavorites = false);
        await _loadLivePage('/');
        break;
      case 1:
        _nearbyLocationFallback?.cancel();
        await _loadLivePage('/favorites.html');
        break;
      case 2:
        await _openNearbyNeighborhoodPage();
        break;
      case 3:
        await _openSelectionsPage();
        break;
      case 4:
        _nearbyLocationFallback?.cancel();
        setState(() => _showNativeFavorites = false);
        await _loadLivePage('/profile.html?action=profile');
        break;
    }
  }

  Future<void> _openSelectionsPage() async {
    _nearbyLocationFallback?.cancel();
    setState(() => _showNativeFavorites = false);
    _showSelectionsSummaryOnNextLoad = true;
    try {
      await _controller.runJavaScript(
        'try { sessionStorage.removeItem(${jsonEncode(kSelectionsScrollStorageKey)}); } catch (error) {}',
      );
    } catch (error) {
      debugPrint('[HomeWebView] selections scroll reset skipped: $error');
    }
    await _loadLivePage(kSelectionsPath);
  }

  Future<void> _revealSelectionsSummaryAtTop() async {
    try {
      await _controller.runJavaScript(r'''
        (function () {
          try {
            sessionStorage.removeItem('aramabul_yeme_icme_selections_scroll_y');
          } catch (error) {}
          var panel = document.querySelector('.yeme-icme-selections-panel');
          var title = document.getElementById('yemeIcmeSelectionsTitle');
          var districts = document.querySelector('.yeme-icme-selections-districts');
          [panel, title, districts].forEach(function (element) {
            if (!element) return;
            element.hidden = false;
            element.removeAttribute('hidden');
            element.style.setProperty('visibility', 'visible', 'important');
            element.style.setProperty('opacity', '1', 'important');
          });
          if (panel) panel.style.setProperty('display', 'block', 'important');
          if (title) title.style.setProperty('display', 'block', 'important');
          if (districts) districts.style.setProperty('display', 'flex', 'important');
          if ('scrollRestoration' in history) history.scrollRestoration = 'manual';
          window.requestAnimationFrame(function () {
            window.scrollTo(0, 0);
          });
        })();
      ''');
    } catch (error) {
      debugPrint('[HomeWebView] selections summary reveal failed: $error');
    }
  }

  Future<void> _openNearbyNeighborhoodPage() async {
    _nearbyLocationFallback?.cancel();
    setState(() => _showNativeFavorites = false);

    _nearbyLocationFallback = Timer(const Duration(seconds: 7), () {
      if (!mounted) return;
      debugPrint(
        '[HomeWebView] nearby location fallback opened generic nearby',
      );
      unawaited(_loadLivePage('/yeme-icme.html?nearby=1&limit=200'));
    });

    try {
      await _controller.runJavaScript('''
        (function() {
          var bridge = window.AramaBulIOS || window.AramaBulAndroid;
          function send(payload) {
            try {
              bridge.postMessage(JSON.stringify(Object.assign({
                action: 'openNearbyNeighborhood'
              }, payload || {})));
            } catch (error) {}
          }
          if (!bridge || !bridge.postMessage || typeof window.ARAMABUL_GET_OR_DETECT_LOCATION !== 'function') {
            send({});
            return;
          }
          Promise.race([
            Promise.resolve().then(function() {
              return window.ARAMABUL_GET_OR_DETECT_LOCATION();
            }),
            new Promise(function(resolve) {
              setTimeout(function() { resolve(null); }, 6000);
            })
          ]).then(function(location) {
            send(location || {});
          }).catch(function() {
            send({});
          });
        })();
      ''');
    } catch (error) {
      debugPrint('[HomeWebView] nearby bridge failed: $error');
      _nearbyLocationFallback?.cancel();
      await _loadLivePage('/yeme-icme.html?nearby=1&limit=200');
    }
  }

  Future<void> _openNearbyNeighborhoodFromPayload(
    Map<String, dynamic> data,
  ) async {
    _nearbyLocationFallback?.cancel();
    final district = (data['district'] as String? ?? '').trim();
    final neighborhood = (data['neighborhood'] as String? ?? '').trim();

    if (district.isEmpty) {
      await _loadLivePage('/yeme-icme.html?nearby=1&limit=200');
      return;
    }

    final query = <String, String>{'district': district, 'limit': '200'};
    if (neighborhood.isNotEmpty) {
      query['neighborhood'] = neighborhood;
    }
    final uri = Uri(path: '/yeme-icme.html', queryParameters: query);
    await _loadLivePage(uri.toString());
  }

  void _startLoadingWatchdog(String reason) {
    _loadingWatchdog?.cancel();
    _loadingWatchdog = Timer(const Duration(seconds: 8), () async {
      if (!mounted || (!_isLoading && !_isPageTransitioning)) return;
      final currentUrl = await _controller.currentUrl();
      debugPrint(
        '[HomeWebView] loading watchdog released overlay '
        'reason=$reason progress=$_progress url=$currentUrl',
      );
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _isPageTransitioning = false;
        _hasLoadedAtLeastOnce = true;
      });
    });
  }

  void _showOfflineState([String? message]) {
    if (!mounted) return;
    setState(() {
      _isOffline = true;
      _isLoading = false;
      _isPageTransitioning = false;
      _lastError = message;
    });
  }

  Future<void> _reload() async {
    setState(() {
      _isLoading = true;
      _lastError = null;
    });
    try {
      final online = await _checkConnectivity();
      if (!online) {
        _showOfflineState();
        return;
      }
      if (_hasLoadedAtLeastOnce && !_isOffline) {
        await _controller.reload();
        return;
      }
      await _loadLivePage();
    } catch (e) {
      _showOfflineState(e.toString());
    }
  }

  bool _isMapLikeUrl(Uri uri, String rawUrl) {
    final scheme = uri.scheme.toLowerCase();
    final host = uri.host.toLowerCase();
    final path = uri.path.toLowerCase();
    final raw = rawUrl.toLowerCase();

    if (scheme == 'intent' || scheme == 'geo' || scheme == 'comgooglemaps') {
      return true;
    }
    if (host.contains('maps.google.') || host == 'maps.app.goo.gl') {
      return true;
    }
    if (host.contains('google.com') && path.startsWith('/maps')) {
      return true;
    }
    return raw.contains('google.com/maps') || raw.contains('maps.app.goo.gl');
  }

  Uri _resolveExternalUri(String rawUrl) {
    final raw = rawUrl.trim();
    if (raw.toLowerCase().startsWith('intent://')) {
      final intentPrefix = 'intent://';
      final intentIndex = raw.indexOf('#Intent;');
      final body = intentIndex >= 0 ? raw.substring(0, intentIndex) : raw;
      final meta = intentIndex >= 0 ? raw.substring(intentIndex) : '';
      final defaultHostPath = body.substring(intentPrefix.length);
      var scheme = 'https';
      final schemeMatch = RegExp(r';scheme=([^;]+);').firstMatch(meta);
      if (schemeMatch != null) {
        scheme = (schemeMatch.group(1) ?? 'https').trim();
      }
      return Uri.parse('$scheme://$defaultHostPath');
    }
    return Uri.parse(raw);
  }

  bool _isDeepLink(Uri uri) {
    final host = uri.host.toLowerCase();
    return host == kDeepLinkHost || host == kDeepLinkHostWww;
  }

  Future<NavigationDecision> _onNavigationRequest(
    NavigationRequest request,
  ) async {
    if (!request.isMainFrame) {
      debugPrint('[HomeWebView] subframe navigation allowed: ${request.url}');
      return NavigationDecision.navigate;
    }
    final rawUrl = request.url.trim();
    debugPrint('[HomeWebView] navigation request: $rawUrl');
    final parsed = Uri.tryParse(rawUrl);
    if (parsed == null) return NavigationDecision.navigate;

    if (_isDeepLink(parsed)) {
      debugPrint('[HomeWebView] navigation decision: navigate internal');
      return NavigationDecision.navigate;
    }

    final scheme = parsed.scheme.toLowerCase();
    final shouldOpenExternally =
        _isMapLikeUrl(parsed, rawUrl) ||
        (scheme != 'http' &&
            scheme != 'https' &&
            scheme != 'about' &&
            scheme != 'file' &&
            scheme != 'data' &&
            scheme != 'javascript');

    if (!shouldOpenExternally) {
      debugPrint('[HomeWebView] navigation decision: navigate');
      return NavigationDecision.navigate;
    }

    if (_isMapLikeUrl(parsed, rawUrl) &&
        _suppressExternalMapsUntil != null &&
        DateTime.now().isBefore(_suppressExternalMapsUntil!)) {
      debugPrint(
        '[HomeWebView] navigation decision: suppress external map $rawUrl',
      );
      return NavigationDecision.prevent;
    }

    Uri externalUri;
    try {
      externalUri = _resolveExternalUri(rawUrl);
    } catch (error) {
      debugPrint('[HomeWebView] external navigation parse failed: $error');
      return NavigationDecision.prevent;
    }
    debugPrint('[HomeWebView] navigation decision: open external $externalUri');
    await launchUrl(externalUri, mode: LaunchMode.externalApplication);
    return NavigationDecision.prevent;
  }

  void _setupJsBridge() {
    for (final channel in ['AramaBulIOS', 'AramaBulAndroid']) {
      _controller.addJavaScriptChannel(
        channel,
        onMessageReceived: (message) => _handleJsMessage(message.message),
      );
    }
  }

  void _handleJsMessage(String raw) {
    try {
      final data = jsonDecode(raw) as Map<String, dynamic>;
      final action = data['action'] as String? ?? '';

      switch (action) {
        case 'console_log':
          final type = data['type'] as String? ?? 'log';
          final message = data['message'] as String? ?? '';
          debugPrint('[WebViewConsole-$type] $message');
          break;
        case 'auth_snapshot':
          final usersRaw = data['usersRaw'] as String? ?? '[]';
          final sessionRaw = data['sessionRaw'] as String? ?? '';
          SharedPreferences.getInstance().then((prefs) {
            try {
              final decodedUsers = jsonDecode(usersRaw);
              if (decodedUsers is List) {
                final normalizedUsers = jsonEncode(decodedUsers);
                prefs.setString(_kNativeUsersKey, normalizedUsers);
                prefs.setString(_kAuthUsersKey, normalizedUsers);
              }
            } catch (e) {
              debugPrint('[AuthSync] users snapshot parse failed: $e');
            }

            try {
              if (sessionRaw.trim().isNotEmpty) {
                final decodedSession = jsonDecode(sessionRaw);
                if (decodedSession is Map) {
                  final name = decodedSession['name'] as String? ?? '';
                  final email = decodedSession['email'] as String? ?? '';
                  if (name.isNotEmpty && email.isNotEmpty) {
                    prefs.setString(_kLegacyAuthNameKey, name);
                    prefs.setString(_kLegacyAuthEmailKey, email);
                    prefs.setString(_kAuthSessionKey, sessionRaw);
                  }
                }
              } else {
                prefs.remove(_kLegacyAuthNameKey);
                prefs.remove(_kLegacyAuthEmailKey);
                prefs.remove(_kAuthSessionKey);
              }
            } catch (e) {
              debugPrint('[AuthSync] session snapshot parse failed: $e');
            }
          });
          break;
        case 'getAppInfo':
          _controller.runJavaScript(
            'window.__ARAMABUL_APP__ = ${jsonEncode({'platform': 'ios', 'version': kAppVersion, 'build': kAppBuildNumber, 'isApp': true})}',
          );
          break;
        case 'shareVenue':
          final title = data['title'] as String? ?? 'AramaBul';
          final url = data['url'] as String? ?? kLiveUrl;
          SharePlus.instance.share(ShareParams(text: '$title $url'));
          break;
        case 'suppressExternalMaps':
          final milliseconds = (data['milliseconds'] as num?)?.toInt() ?? 1500;
          final safeMilliseconds = milliseconds.clamp(300, 5000);
          _suppressExternalMapsUntil = DateTime.now().add(
            Duration(milliseconds: safeMilliseconds),
          );
          debugPrint(
            '[HomeWebView] suppress external maps for ${safeMilliseconds}ms',
          );
          break;
        case 'google_signin':
          unawaited(_handleGoogleSignInFromWebView());
          break;
        case 'apple_signin':
          unawaited(_handleAppleSignInFromWebView());
          break;
        case 'login_success':
          final loginName = data['name'] as String? ?? '';
          final loginEmail = data['email'] as String? ?? '';
          SharedPreferences.getInstance().then((prefs) async {
            await prefs.setString(_kLegacyAuthNameKey, loginName);
            await prefs.setString(_kLegacyAuthEmailKey, loginEmail);
            await prefs.setString(
              _kAuthSessionKey,
              jsonEncode({'name': loginName, 'email': loginEmail}),
            );
          });
          break;
        case 'openFavorites':
          _loadLivePage('/favorites.html');
          break;
        case 'openNearbyNeighborhood':
          unawaited(_openNearbyNeighborhoodFromPayload(data));
          break;
        case 'logout':
        case 'accountDeleted':
          _resetSession();
          break;
      }
    } catch (e) {
      debugPrint('JS bridge parse error: $e');
    }
  }

  Future<void> _resetSession() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kLegacyAuthNameKey);
    await prefs.remove(_kLegacyAuthEmailKey);
    await prefs.remove(_kAuthSessionKey);
    try {
      await GoogleSignIn.instance.signOut();
    } catch (_) {}
    final client = HttpClient();
    try {
      final request = await client.postUrl(
        Uri.parse('$kLiveUrl/api/auth/logout'),
      );
      request.headers.set('Accept', 'application/json');
      final response = await request.close();
      await response.drain<void>();
    } catch (error) {
      debugPrint('[AuthSync] Server logout skipped: $error');
    } finally {
      client.close();
    }
    try {
      await _controller.runJavaScript('''
        window.__ARAMABUL_NATIVE_AUTH_LOGGED_OUT__ = true;
        try { localStorage.removeItem('aramabul.auth.session.v1'); } catch(e) {}
        try { localStorage.removeItem('auth_user_name'); } catch(e) {}
        try { localStorage.removeItem('auth_user_email'); } catch(e) {}
        try { sessionStorage.removeItem('aramabul.auth.session.v1'); } catch(e) {}
        try { sessionStorage.removeItem('auth_user_name'); } catch(e) {}
        try { sessionStorage.removeItem('auth_user_email'); } catch(e) {}
        try { window.ARAMABUL_RUNTIME && window.ARAMABUL_RUNTIME.removeStorageValue && window.ARAMABUL_RUNTIME.removeStorageValue('aramabul.auth.session.v1'); } catch(e) {}
        try { document.dispatchEvent(new CustomEvent('aramabul:authchange')); } catch(e) {}
      ''');
    } catch (error) {
      debugPrint('[AuthSync] Web session reset skipped: $error');
    }
    await WebViewCookieManager().clearCookies();
    if (!mounted) return;
    await _loadLivePage('/profile.html?action=login&appLogout=1');
  }

  Future<Map<String, String>> _registerSocialLogin({
    required String provider,
    required String email,
    required String name,
    required String providerId,
    required String idToken,
    String state = '',
  }) async {
    final client = HttpClient();
    try {
      final request = await client.postUrl(
        Uri.parse('$kLiveUrl/api/auth/social-login'),
      );
      request.headers.set('Content-Type', 'application/json');
      request.headers.set('Accept', 'application/json');
      request.headers.set('X-AramaBul-App-Platform', 'ios');
      request.headers.set('X-AramaBul-App-Build', kAppBuildNumber);
      request.write(
        jsonEncode({
          'provider': provider,
          'email': email,
          'name': name,
          'providerId': providerId,
          'idToken': idToken,
          if (state.isNotEmpty) 'state': state,
        }),
      );
      final response = await request.close();
      await _syncSetCookieHeadersToWebView(
        response.headers[HttpHeaders.setCookieHeader],
      );
      final body = await response.transform(utf8.decoder).join();
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw HttpException('Social login failed: ${response.statusCode}');
      }

      final payload = jsonDecode(body) as Map<String, dynamic>;
      final user = payload['user'] as Map<String, dynamic>? ?? const {};
      return {
        'name': (user['displayName'] as String? ?? name).trim(),
        'email': (user['email'] as String? ?? email).trim(),
      };
    } finally {
      client.close();
    }
  }

  Future<Map<String, String>> _requestAppleNativeState() async {
    final client = HttpClient();
    try {
      final request = await client.postUrl(
        Uri.parse('$kLiveUrl/api/auth/apple-native-start'),
      );
      request.headers.set('Content-Type', 'application/json');
      request.headers.set('Accept', 'application/json');
      request.headers.set('X-AramaBul-App-Platform', 'ios');
      request.headers.set('X-AramaBul-App-Build', kAppBuildNumber);
      request.write('{}');
      final response = await request.close();
      final body = await response.transform(utf8.decoder).join();
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw HttpException(
          'Apple state request failed: ${response.statusCode}',
        );
      }
      final payload = jsonDecode(body) as Map<String, dynamic>;
      final state = (payload['state'] ?? '').toString().trim();
      final nonce = (payload['nonce'] ?? '').toString().trim();
      if (payload['ok'] != true ||
          !state.startsWith('aramabul_ios_v1_') ||
          state.length < 32 ||
          nonce.length < 32) {
        throw const FormatException('Apple giriş oturumu alınamadı.');
      }
      return {'state': state, 'nonce': nonce};
    } finally {
      client.close();
    }
  }

  Future<void> _syncSetCookieHeadersToWebView(
    List<String>? setCookieHeaders,
  ) async {
    if (setCookieHeaders == null || setCookieHeaders.isEmpty) return;

    final cookieManager = WebViewCookieManager();
    for (final header in setCookieHeaders) {
      try {
        final cookie = Cookie.fromSetCookieValue(header);
        if (cookie.name.isEmpty || cookie.value.isEmpty) continue;

        await cookieManager.setCookie(
          WebViewCookie(
            name: cookie.name,
            value: cookie.value,
            domain: 'aramabul.com',
            path: cookie.path?.isNotEmpty == true ? cookie.path! : '/',
          ),
        );
      } catch (error) {
        debugPrint('[AuthSync] Cookie sync failed: $error');
      }
    }
  }

  Future<void> _syncSocialSessionToWeb({
    required String name,
    required String email,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kLegacyAuthNameKey, name);
    await prefs.setString(_kLegacyAuthEmailKey, email);

    final sessionLiteral = jsonEncode(
      jsonEncode({'name': name, 'email': email}),
    );
    await prefs.setString(
      _kAuthSessionKey,
      jsonEncode({'name': name, 'email': email}),
    );
    await _controller.runJavaScript('''
      try { localStorage.setItem('aramabul.auth.session.v1', $sessionLiteral); } catch(e) {}
      try { document.dispatchEvent(new CustomEvent('aramabul:authchange')); } catch(e) {}
      try {
        var nextUrl = new URL(window.location.href);
        nextUrl.searchParams.set('appAuthRefresh', Date.now().toString());
        window.location.replace(nextUrl.pathname + nextUrl.search + nextUrl.hash);
      } catch (error) {
        window.location.href = window.location.href.split('#')[0] + '?appAuthRefresh=' + Date.now();
      }
    ''');
  }

  Future<void> _handleGoogleSignInFromWebView() async {
    if (!_beginSocialSignIn('google')) return;
    try {
      await _setSocialButtonState(
        provider: 'google',
        loading: true,
        message: 'Google hesabınıza yönlendiriliyorsunuz...',
      );
      await _initGoogleSignIn();
      if (!GoogleSignIn.instance.supportsAuthenticate()) {
        throw const GoogleSignInException(
          code: GoogleSignInExceptionCode.uiUnavailable,
          description: 'Bu cihaz Google kimlik doğrulama ekranını açamıyor.',
        );
      }
      final account = await GoogleSignIn.instance.authenticate();
      final idToken = account.authentication.idToken ?? '';
      if (idToken.isEmpty) {
        throw const FormatException('Google kimlik belirteci alınamadı.');
      }

      final name = account.displayName ?? '';
      final email = account.email;

      final session = await _registerSocialLogin(
        provider: 'google',
        email: email,
        name: name,
        providerId: account.id,
        idToken: idToken,
      );
      await _syncSocialSessionToWeb(
        name: session['name'] ?? name,
        email: session['email'] ?? email,
      );
    } on GoogleSignInException catch (error) {
      debugPrint(
        '[GoogleSignIn] Error code=${error.code} '
        'description=${error.description} details=${error.details}',
      );
      if (error.code == GoogleSignInExceptionCode.canceled) {
        await _setSocialButtonState(provider: 'google', loading: false);
        return;
      }
      await _setSocialButtonState(
        provider: 'google',
        loading: false,
        error:
            error.code == GoogleSignInExceptionCode.clientConfigurationError ||
                error.code ==
                    GoogleSignInExceptionCode.providerConfigurationError
            ? 'Google giriş yapılandırması doğrulanamadı.'
            : 'Google ile giriş başlatılamadı.',
      );
    } catch (error) {
      debugPrint('[GoogleSignIn] Error: $error');
      await _setSocialButtonState(
        provider: 'google',
        loading: false,
        error: 'Google ile giriş tamamlanamadı.',
      );
    } finally {
      _finishSocialSignIn('google');
    }
  }

  Future<void> _handleAppleSignInFromWebView() async {
    if (!_beginSocialSignIn('apple')) return;
    try {
      await _setSocialButtonState(
        provider: 'apple',
        loading: true,
        message: 'Apple hesabınıza yönlendiriliyorsunuz...',
      );
      final appleStart = await _requestAppleNativeState();
      final state = appleStart['state'] ?? '';
      final nonce = appleStart['nonce'] ?? '';
      final credential = await SignInWithApple.getAppleIDCredential(
        scopes: const [
          AppleIDAuthorizationScopes.email,
          AppleIDAuthorizationScopes.fullName,
        ],
        nonce: nonce,
        state: state,
      );
      final returnedState = credential.state?.trim() ?? '';
      if (returnedState.isNotEmpty && returnedState != state) {
        throw const FormatException('Apple giriş durumu eşleşmedi.');
      }
      final providerId = credential.userIdentifier?.trim() ?? '';
      final idToken = credential.identityToken?.trim() ?? '';
      if (providerId.isEmpty) {
        throw const FormatException('Apple kullanıcı kimliği alınamadı.');
      }
      if (idToken.isEmpty) {
        throw const FormatException('Apple kimlik belirteci alınamadı.');
      }

      final prefs = await SharedPreferences.getInstance();
      final accountKey = 'apple_account_$providerId';
      final stored = prefs.getString(accountKey);
      final storedAccount = stored == null
          ? <String, dynamic>{}
          : jsonDecode(stored) as Map<String, dynamic>;
      final receivedName = [
        credential.givenName?.trim() ?? '',
        credential.familyName?.trim() ?? '',
      ].where((part) => part.isNotEmpty).join(' ');
      final name = receivedName.isNotEmpty
          ? receivedName
          : (storedAccount['name'] as String? ?? 'Apple kullanıcısı');
      final email =
          credential.email?.trim() ?? (storedAccount['email'] as String? ?? '');

      final session = await _registerSocialLogin(
        provider: 'apple',
        email: email,
        name: name,
        providerId: providerId,
        idToken: idToken,
        state: state,
      );
      final sessionName = session['name'] ?? name;
      final sessionEmail = session['email'] ?? email;
      await prefs.setString(
        accountKey,
        jsonEncode({'name': sessionName, 'email': sessionEmail}),
      );
      await _syncSocialSessionToWeb(name: sessionName, email: sessionEmail);
    } on SignInWithAppleAuthorizationException catch (error) {
      if (error.code == AuthorizationErrorCode.canceled) {
        await _setSocialButtonState(provider: 'apple', loading: false);
        return;
      }
      await _setSocialButtonState(
        provider: 'apple',
        loading: false,
        error: 'Apple ile giriş başarısız.',
      );
    } catch (error) {
      debugPrint('[AppleSignIn] Error: $error');
      await _setSocialButtonState(
        provider: 'apple',
        loading: false,
        error: 'Apple ile giriş başarısız.',
      );
    } finally {
      _finishSocialSignIn('apple');
    }
  }

  bool _beginSocialSignIn(String provider) {
    if (_socialSignInInProgress) {
      debugPrint(
        '[SocialSignIn] Ignored duplicate $provider request; '
        '$_activeSocialProvider is already active.',
      );
      return false;
    }
    _socialSignInInProgress = true;
    _activeSocialProvider = provider;
    return true;
  }

  void _finishSocialSignIn(String provider) {
    if (_activeSocialProvider != provider) return;
    _socialSignInInProgress = false;
    _activeSocialProvider = null;
  }

  Future<void> _setSocialButtonState({
    required String provider,
    required bool loading,
    String? message,
    String? error,
  }) {
    final providerLiteral = jsonEncode(provider);
    final messageLiteral = jsonEncode(error ?? message ?? '');
    final color = error == null ? '#4a90d9' : '#e74c3c';
    return _controller.runJavaScript('''
      document.querySelectorAll('[data-native-social-provider="' + $providerLiteral + '"]').forEach(function(btn) {
        btn.disabled = ${loading ? 'true' : 'false'};
        btn.style.opacity = ${loading ? "'0.6'" : "'1'"};
      });
      var msg = document.getElementById('appLoginMsg') ||
        document.getElementById('settingsLoginMessage') ||
        document.getElementById('accountLoginMessage');
      if (msg) {
        msg.style.color = '$color';
        msg.textContent = $messageLiteral;
      }
    ''');
  }

  Future<void> _injectAppBridge() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final authName = prefs.getString(_kLegacyAuthNameKey) ?? '';
      final authEmail = prefs.getString(_kLegacyAuthEmailKey) ?? '';
      final authSessionJson = (authName.isNotEmpty && authEmail.isNotEmpty)
          ? jsonEncode({'name': authName, 'email': authEmail})
          : '';
      final nativeUsersRaw = prefs.getString(_kAuthUsersKey) ?? '[]';
      final appInfoLiteral = jsonEncode({
        'platform': 'ios',
        'version': kAppVersion,
        'build': kAppBuildNumber,
        'isApp': true,
      });
      final usersLiteral = jsonEncode(nativeUsersRaw);
      final sessionLiteral = jsonEncode(authSessionJson);
      final webCacheLiteral = jsonEncode(kAppWebCacheVersion);

      await _controller.runJavaScript('''
        try {
          window.__ARAMABUL_APP__ = $appInfoLiteral;
          try {
            localStorage.setItem('aramabul.auth.users.v1', $usersLiteral);
          } catch(e) {}
          if ($sessionLiteral) {
            try { localStorage.setItem('aramabul.auth.session.v1', $sessionLiteral); } catch(e) {}
          } else {
            try { localStorage.removeItem('aramabul.auth.session.v1'); } catch(e) {}
          }
          window.ARAMABUL_GOOGLE_SIGN_IN = function() {
            var bridge = window.AramaBulIOS || window.AramaBulAndroid;
            if (bridge) {
              bridge.postMessage(JSON.stringify({ action: 'google_signin' }));
            }
          };
          window.ARAMABUL_APPLE_SIGN_IN = function() {
            var bridge = window.AramaBulIOS || window.AramaBulAndroid;
            if (bridge) {
              bridge.postMessage(JSON.stringify({ action: 'apple_signin' }));
            }
          };
          try {
            (function installNativeAuthBridge() {
              if (window.__ARAMABUL_NATIVE_AUTH_BRIDGE__) return;
              window.__ARAMABUL_NATIVE_AUTH_BRIDGE__ = true;

              function bridge() {
                return window.AramaBulIOS || window.AramaBulAndroid;
              }

              function post(action) {
                var targetBridge = bridge();
                if (!targetBridge || !targetBridge.postMessage) return false;
                targetBridge.postMessage(JSON.stringify({ action: action }));
                return true;
              }

              function stop(event) {
                event.preventDefault();
                event.stopPropagation();
                event.stopImmediatePropagation();
              }

              function handleSocial(event) {
                var target = event.target && event.target.closest
                  ? event.target.closest('[data-native-social-provider], [data-profile-auth-google-fallback], #customGoogleSignInBtn, #customAppleSignInBtn, #accountGoogleSignInBtn, #appGoogleSignInBtn, #appAppleSignInBtn')
                  : null;
                if (!target) return;
                var provider = String(target.getAttribute('data-native-social-provider') || '').toLowerCase();
                if (!provider && target.hasAttribute('data-profile-auth-google-fallback')) provider = 'google';
                if (!provider && /google/i.test(target.id || '')) provider = 'google';
                if (!provider && /apple/i.test(target.id || '')) provider = 'apple';
                if (provider !== 'google' && provider !== 'apple') return;
                stop(event);
                post(provider + '_signin');
              }

              function clearWebSession() {
                ['aramabul.auth.session.v1', 'auth_user_name', 'auth_user_email'].forEach(function(key) {
                  try { localStorage.removeItem(key); } catch (error) {}
                  try { sessionStorage.removeItem(key); } catch (error) {}
                });
                try {
                  if (window.ARAMABUL_RUNTIME && window.ARAMABUL_RUNTIME.removeStorageValue) {
                    window.ARAMABUL_RUNTIME.removeStorageValue('aramabul.auth.session.v1');
                  }
                } catch (error) {}
              }

              function handleLogout(event) {
                var target = event.target && event.target.closest
                  ? event.target.closest('[data-settings-logout-trigger], #settingsSignOutBtn, #accountLogoutBtn, [data-native-logout]')
                  : null;
                if (!target) return;
                stop(event);
                clearWebSession();
                try { document.dispatchEvent(new CustomEvent('aramabul:authchange')); } catch (error) {}
                post('logout');
              }

              window.addEventListener('click', handleSocial, true);
              document.addEventListener('click', handleLogout, true);

              function revealNativeButtons() {
                document.querySelectorAll('.aramabul-inline-auth-social').forEach(function(container) {
                  if (container.querySelector('[data-native-social-provider="apple"]')) return;
                  var button = document.createElement('button');
                  button.type = 'button';
                  button.className = 'aramabul-inline-auth-google-fallback aramabul-inline-auth-apple';
                  button.setAttribute('data-native-social-provider', 'apple');
                  button.setAttribute('aria-label', 'Apple ile Giriş Yap');
                  button.innerHTML = '<svg viewBox="0 0 24 24" width="20" height="20" aria-hidden="true"><path fill="currentColor" d="M17.1 12.5c0-2.5 2.1-3.7 2.2-3.8-1.2-1.7-3-1.9-3.7-1.9-1.6-.2-3.1.9-3.9.9-.8 0-2-.9-3.3-.9-1.7 0-3.3 1-4.2 2.5-1.8 3.1-.5 7.8 1.3 10.3.9 1.3 1.9 2.7 3.3 2.6 1.3-.1 1.8-.8 3.4-.8 1.6 0 2 .8 3.4.8 1.4 0 2.3-1.3 3.2-2.6 1-1.5 1.4-2.9 1.5-3-.1 0-3.2-1.2-3.2-4.1ZM14.6 5.2c.7-.9 1.2-2.1 1.1-3.2-1.1 0-2.4.7-3.2 1.6-.7.8-1.3 2-1.1 3.1 1.2.1 2.4-.6 3.2-1.5Z"></path></svg><span>Apple ile Giriş Yap</span>';
                  container.appendChild(button);
                });
                document.querySelectorAll('[data-native-social-provider], [data-profile-auth-google-fallback], #customGoogleSignInBtn, #customAppleSignInBtn, #accountGoogleSignInBtn, #appGoogleSignInBtn, #appAppleSignInBtn').forEach(function(button) {
                  button.hidden = false;
                  button.removeAttribute('hidden');
                  button.removeAttribute('disabled');
                  button.style.setProperty('display', 'flex', 'important');
                  button.style.setProperty('visibility', 'visible', 'important');
                });
                document.querySelectorAll('.gsi-button-container').forEach(function(container) {
                  container.remove();
                });
                document.querySelectorAll('[data-profile-auth-google-slot]').forEach(function(slot) {
                  slot.style.display = 'none';
                });
              }

              revealNativeButtons();
              window.setTimeout(revealNativeButtons, 250);
              window.setTimeout(revealNativeButtons, 1000);
              try {
                new MutationObserver(revealNativeButtons).observe(document.documentElement, {
                  childList: true,
                  subtree: true
                });
              } catch (error) {}
            })();
          } catch(e) {}
          try {
            (function renderNativeAppVersion() {
              function render() {
                var app = window.__ARAMABUL_APP__ || {};
                if (!app.isApp) return;
                var version = String(app.version || '').trim();
                var build = String(app.build || '').trim();
                if (!version && !build) return;
                var row = document.querySelector('[data-app-version-row]');
                var text = document.querySelector('[data-app-version-text]');
                var sidebar = document.querySelector('.settings-sidebar-card');
                if (!row && sidebar) {
                  row = document.createElement('div');
                  row.className = 'settings-app-version';
                  row.setAttribute('data-app-version-row', '');
                  row.innerHTML = '<span class="settings-app-version-label">Uygulama sürümü</span><span class="settings-app-version-value" data-app-version-text></span>';
                  sidebar.appendChild(row);
                  text = row.querySelector('[data-app-version-text]');
                }
                if (!row || !text) return;
                text.textContent = build ? 'AB ' + (version || 'app') + '+' + build : 'AB ' + version;
                row.hidden = false;
                row.style.display = 'grid';
              }
              render();
              window.setTimeout(render, 250);
              window.setTimeout(render, 1000);
              document.addEventListener('DOMContentLoaded', render);
              document.addEventListener('aramabul:appready', render);
              document.addEventListener('aramabul:authchange', render);
            })();
          } catch(e) {}
          try {
            (function removeWebBottomNavForIOS() {
              function removeNav() {
                try {
                  document.querySelectorAll('.mobile-bottom-nav').forEach(function (node) {
                    node.remove();
                  });
                  if (document.body) {
                    document.body.classList.remove('mobile-bottom-nav-visible');
                    document.body.style.paddingBottom = '0px';
                  }
                } catch (error) {}
              }
              removeNav();
              window.setTimeout(removeNav, 100);
              window.setTimeout(removeNav, 350);
              window.setTimeout(removeNav, 1000);
              window.setTimeout(removeNav, 2500);
              try {
                new MutationObserver(removeNav).observe(document.documentElement, {
                  childList: true,
                  subtree: true
                });
              } catch (error) {}
            })();
          } catch(e) {}
          try {
            (function installIOSDirectAppNav() {
              if (window.__ARAMABUL_IOS_DIRECT_APP_NAV__) {
                return;
              }
              window.__ARAMABUL_IOS_DIRECT_APP_NAV__ = true;

              function postOpenFavorites() {
                try {
                  var bridge = window.AramaBulIOS || window.AramaBulAndroid;
                  if (bridge && bridge.postMessage) {
                    bridge.postMessage(JSON.stringify({ action: 'openFavorites' }));
                    return true;
                  }
                } catch (error) {
                  return false;
                }
                return false;
              }

              function handleDirectNav(event) {
                var target = event.target && event.target.closest
                  ? event.target.closest('[data-mobile-nav="favorites"], a[href="favorites.html"], a[href="/favorites.html"]')
                  : null;
                if (!target) {
                  return;
                }
                event.preventDefault();
                event.stopPropagation();
                event.stopImmediatePropagation();
                if (window.ARAMABUL_HIDE_NAV_TOAST) {
                  try { window.ARAMABUL_HIDE_NAV_TOAST(); } catch (error) {}
                }
                if (!postOpenFavorites()) {
                  window.location.assign('/favorites.html?appCache=' + encodeURIComponent($webCacheLiteral));
                }
              }

              function bindExistingButtons() {
                document.querySelectorAll('[data-mobile-nav="favorites"], a[href="favorites.html"], a[href="/favorites.html"]').forEach(function (target) {
                  if (target.__aramabulIOSFavoritesBound) {
                    return;
                  }
                  target.__aramabulIOSFavoritesBound = true;
                  target.addEventListener('click', handleDirectNav, true);
                });
              }

              window.addEventListener('pointerdown', handleDirectNav, true);
              window.addEventListener('touchstart', handleDirectNav, true);
              window.addEventListener('click', handleDirectNav, true);
              document.addEventListener('click', handleDirectNav, true);
              bindExistingButtons();
              window.setTimeout(bindExistingButtons, 250);
              window.setTimeout(bindExistingButtons, 1000);
              window.setTimeout(bindExistingButtons, 2500);
              try {
                new MutationObserver(bindExistingButtons).observe(document.documentElement, {
                  childList: true,
                  subtree: true
                });
              } catch (error) {}
            })();
          } catch(e) {}
          try {
            (function installAppLocationNavigationBypass() {
              if (window.__ARAMABUL_APP_LOCATION_NAV_BYPASS__) {
                return;
              }
              window.__ARAMABUL_APP_LOCATION_NAV_BYPASS__ = true;

              function stripNearbyUrl(rawHref, options) {
                var href = String(rawHref || '').trim();
                if (!href) {
                  return '';
                }
                var preserveNearby = Boolean(options && options.preserveNearby);
                try {
                  var url = new URL(href, window.location.href);
                  if (!preserveNearby) {
                    url.searchParams.delete('nearby');
                    url.searchParams.delete('neighborhood');
                  }
                  return url.pathname + url.search + url.hash;
                } catch (error) {
                  if (preserveNearby) {
                    return href;
                  }
                  return href
                    .replace(/[?&]nearby=1\b/g, '')
                    .replace(/[?&]neighborhood=[^&]*/g, '');
                }
              }

              function isDiscoveryHref(href) {
                try {
                  var path = new URL(String(href || ''), window.location.href).pathname;
                  return /(yeme-icme|gezi|hizmetler|saglik|kultur|sanat)[.]html/.test(path);
                } catch (error) {
                  return String(href || '').indexOf('.html') !== -1;
                }
              }

              function handleClick(event) {
                var target = event.target && event.target.closest
                  ? event.target.closest('[data-mobile-nav="nearby"], .top-city-card, .category-home-card, .home-subcategory-card, .home-subcat-chip, .home-food-card')
                  : null;
                if (!target) {
                  return;
                }

                var href = target.getAttribute('href') || '';
                var isNearbyTrigger = target.getAttribute('data-mobile-nav') === 'nearby';
                var shouldBypass = isNearbyTrigger || target.matches('.home-subcategory-card, .home-subcat-chip, .home-food-card');
                if (!shouldBypass && !isDiscoveryHref(href)) {
                  return;
                }

                if (target.hasAttribute('data-home-subcategory-trigger') && !isNearbyTrigger) {
                  return;
                }

                var nextHref = stripNearbyUrl(isNearbyTrigger ? 'yeme-icme.html?nearby=1' : (href || window.location.pathname), { preserveNearby: isNearbyTrigger });
                if (!nextHref) {
                  return;
                }

                event.preventDefault();
                event.stopPropagation();
                event.stopImmediatePropagation();
                if (window.ARAMABUL_HIDE_NAV_TOAST) {
                  try { window.ARAMABUL_HIDE_NAV_TOAST(); } catch (error) {}
                }
                window.location.assign(nextHref);
              }

              window.addEventListener('click', handleClick, true);

              try {
                var currentUrl = new URL(window.location.href);
                if (currentUrl.searchParams.get('nearby') === '1') {
                  window.__ARAMABUL_APP_NEARBY_ACTIVE__ = true;
                }
              } catch (error) {}
            })();
          } catch(e) {}
          try {
            (function installDirectCategoryNavigation() {
              if (window.__ARAMABUL_DIRECT_CATEGORY_NAV_BOUND__) {
                return;
              }
              window.__ARAMABUL_DIRECT_CATEGORY_NAV_BOUND__ = true;
              document.addEventListener('click', function (event) {
                var target = event.target && event.target.closest
                  ? event.target.closest('.home-subcategory-card, .home-subcat-chip, .home-food-card')
                  : null;
                if (!target) {
                  return;
                }
                if (target.getAttribute('data-mobile-nav') === 'nearby') {
                  return;
                }
                var href = target.getAttribute('href') || '';
                if (!href) {
                  return;
                }
                event.preventDefault();
                event.stopImmediatePropagation();
                window.location.assign(href);
              }, true);
            })();
          } catch(e) {}
          try {
            (function installLocationFailsafe() {
              function wrapLocationDetector() {
                if (typeof window.ARAMABUL_GET_OR_DETECT_LOCATION !== 'function') {
                  return;
                }
                if (window.ARAMABUL_GET_OR_DETECT_LOCATION.__appFailsafe) {
                  return;
                }
                var originalDetector = window.ARAMABUL_GET_OR_DETECT_LOCATION;
                var wrappedDetector = function () {
                  return Promise.race([
                    Promise.resolve().then(function () {
                      return originalDetector.apply(window, arguments);
                    }),
                    new Promise(function (resolve) {
                      window.setTimeout(function () { resolve(null); }, 3000);
                    })
                  ]);
                };
                wrappedDetector.__appFailsafe = true;
                window.ARAMABUL_GET_OR_DETECT_LOCATION = wrappedDetector;
              }
              wrapLocationDetector();
              window.setTimeout(wrapLocationDetector, 250);
              window.setTimeout(wrapLocationDetector, 1000);
              window.setTimeout(wrapLocationDetector, 2500);
              window.setTimeout(wrapLocationDetector, 5000);
              document.addEventListener('DOMContentLoaded', wrapLocationDetector);
              window.addEventListener('load', wrapLocationDetector);
              document.addEventListener('aramabul:appready', wrapLocationDetector);
            })();
          } catch(e) {}
          try {
            document.dispatchEvent(new CustomEvent('aramabul:appready'));
          } catch(e) {}
          try {
            var snapshotUsers = localStorage.getItem('aramabul.auth.users.v1') || '[]';
            var snapshotSession = localStorage.getItem('aramabul.auth.session.v1') || '';
            var bridge = window.AramaBulIOS || window.AramaBulAndroid;
            if (bridge) {
              bridge.postMessage(JSON.stringify({
                action: 'auth_snapshot',
                usersRaw: snapshotUsers,
                sessionRaw: snapshotSession
              }));
            }
          } catch(e) {}

          try {
            document.dispatchEvent(new CustomEvent('aramabul:authchange'));
          } catch(e) {}
        } catch (e) {}
      ''');
    } catch (error) {
      debugPrint('[HomeWebView] App bridge injection failed: $error');
    }
  }

  Future<void> _injectAppVisualOverrides() async {
    try {
      await _controller.runJavaScript(r'''
        (function () {
          var styleId = 'aramabul-ios-visual-overrides';
          var style = document.getElementById(styleId);
          if (!style) {
            style = document.createElement('style');
            style.id = styleId;
            document.head.appendChild(style);
          }

          style.textContent = `
            .aramabul-inline-auth-apple {
              display: flex !important;
              align-items: center !important;
              justify-content: center !important;
              gap: 0.65rem !important;
              margin-top: 0.55rem !important;
              color: #162123 !important;
            }

            .mobile-bottom-nav {
              display: none !important;
              visibility: hidden !important;
              opacity: 0 !important;
              pointer-events: none !important;
            }

            body.mobile-bottom-nav-visible {
              padding-bottom: 0 !important;
            }

            .favorites-page-shell {
              width: min(1220px, calc(100% - 4.8rem)) !important;
            }

            .favorites-page-shell .favorites-page-title {
              font-size: clamp(1.2rem, 1.8vw, 1.8rem) !important;
              font-weight: 650 !important;
              line-height: 1 !important;
              letter-spacing: 0 !important;
            }

            .favorites-page-shell .favorites-grid .istanbul-venue-card {
              border: 1px solid #c9ced4 !important;
              border-radius: 8px !important;
            }

            body.yeme-icme-selections-page .yeme-icme-selections-panel,
            body.yeme-icme-selections-page #yemeIcmeSelectionsTitle,
            body.yeme-icme-selections-page .yeme-icme-selections-districts {
              visibility: visible !important;
              opacity: 1 !important;
            }

            body.yeme-icme-selections-page .yeme-icme-selections-panel,
            body.yeme-icme-selections-page #yemeIcmeSelectionsTitle {
              display: block !important;
            }

            body.yeme-icme-selections-page .yeme-icme-selections-districts {
              display: flex !important;
            }

            @media (max-width: 699px) {
              body.profile-page.settings-page,
              body.profile-page.settings-page .settings-shell,
              body.profile-page.settings-page .settings-layout,
              body.profile-page.settings-page .settings-sidebar-card {
                background: #ffffff !important;
              }

              body.profile-page.settings-page .settings-sidebar-card {
                border: 1px solid #ffffff !important;
                box-shadow: none !important;
              }

              body.profile-page.settings-page
                .settings-sidebar-card
                .settings-row {
                min-height: 48px !important;
              }

              body.profile-page.settings-page
                .settings-sidebar-card
                .settings-row-chevron {
                flex-basis: 28px !important;
                width: 28px !important;
                height: 28px !important;
              }

              body.profile-page.settings-page
                .settings-sidebar-card
                .settings-row-chevron
                svg {
                width: 15px !important;
                height: 15px !important;
              }
            }
          `;

          function dedupeCorporateProfileRows() {
            var sidebar = document.querySelector('.settings-sidebar-card');
            if (!sidebar) {
              return;
            }

            var selectorRows = Array.from(sidebar.querySelectorAll([
              '[data-settings-panel-trigger="corporate"]',
              'a[href="kurumsal-settings.html"]',
              'a[href*="action=corporate"]'
            ].join(',')));
            var labelRows = Array.from(sidebar.querySelectorAll('.settings-row')).filter(function (row) {
              var label = row.querySelector('.settings-row-label');
              return label && label.textContent && label.textContent.trim().toLocaleLowerCase('tr') === 'kurumsal';
            });
            var corporateRows = Array.from(new Set(selectorRows.concat(labelRows)));

            if (corporateRows.length < 2) {
              return;
            }

            var preferred = corporateRows.find(function (row) {
              return row.getAttribute('data-settings-panel-trigger') === 'corporate';
            }) || corporateRows.find(function (row) {
              return (row.getAttribute('href') || '').indexOf('action=corporate') !== -1;
            }) || corporateRows[0];

            corporateRows.forEach(function (row) {
              if (row !== preferred) {
                row.remove();
              }
            });
          }

          function installCorporateProfileDedupe() {
            dedupeCorporateProfileRows();
            window.setTimeout(dedupeCorporateProfileRows, 100);
            window.setTimeout(dedupeCorporateProfileRows, 350);
            window.setTimeout(dedupeCorporateProfileRows, 1000);
            window.setTimeout(dedupeCorporateProfileRows, 2500);
            if (window.__ARAMABUL_IOS_CORPORATE_DEDUPE__) {
              return;
            }
            window.__ARAMABUL_IOS_CORPORATE_DEDUPE__ = true;
            try {
              new MutationObserver(dedupeCorporateProfileRows).observe(document.documentElement, {
                childList: true,
                subtree: true
              });
            } catch (error) {}
          }

          installCorporateProfileDedupe();
          window.setTimeout(installCorporateProfileDedupe, 350);
        })();
      ''');
    } catch (error) {
      debugPrint('[HomeWebView] Visual override injection failed: $error');
    }
  }

  @override
  Widget build(BuildContext context) {
    final showProgress = _isLoading && _progress < 100;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;
        if (await _controller.canGoBack()) {
          await _controller.goBack();
        }
      },
      child: Scaffold(
        backgroundColor: kAppBackgroundColor,
        body: Column(
          children: [
            Container(
              color: kAppBackgroundColor,
              height: MediaQuery.of(context).padding.top,
            ),
            if (showProgress)
              LinearProgressIndicator(
                value: _progress / 100,
                color: kAppProgressColor,
                backgroundColor: const Color(0xFFF1F3F5),
              ),
            Expanded(
              child: Stack(
                children: [
                  if (_showNativeFavorites)
                    NativeFavoritesView(
                      onOpenVenue: (venue) {
                        final domainKey =
                            (venue['domainKey'] as String? ?? 'yeme-icme')
                                .trim();
                        final slug = (venue['slug'] as String? ?? '').trim();
                        final path = slug.isEmpty
                            ? '/${domainKey.isEmpty ? 'yeme-icme' : domainKey}.html'
                            : '/${domainKey.isEmpty ? 'yeme-icme' : domainKey}.html?venue=${Uri.encodeQueryComponent(slug)}';
                        setState(() => _showNativeFavorites = false);
                        unawaited(_loadLivePage(path));
                      },
                    )
                  else if (_hasLoadedAtLeastOnce && !_isOffline)
                    WebViewWidget(controller: _controller),
                  if (_isOffline)
                    OfflineView(
                      details: kDebugMode ? _lastError : null,
                      onRetry: _reload,
                    ),
                  if (!_showNativeFavorites &&
                      !_isOffline &&
                      (_isPageTransitioning || !_hasLoadedAtLeastOnce))
                    Positioned.fill(
                      child: Container(
                        color: kAppBackgroundColor,
                        child: const Center(
                          child: CircularProgressIndicator(
                            color: kAppProgressColor,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
        bottomNavigationBar: NavigationBarTheme(
          data: NavigationBarThemeData(
            backgroundColor: const Color(0xFFE0E0E0),
            elevation: 0,
            indicatorColor: Colors.transparent,
            surfaceTintColor: const Color(0xFFE0E0E0),
            labelTextStyle: WidgetStateProperty.resolveWith<TextStyle>((
              states,
            ) {
              final selected = states.contains(WidgetState.selected);
              return TextStyle(
                color: const Color(0xFF29495C),
                fontSize: 10,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              );
            }),
            iconTheme: WidgetStateProperty.resolveWith<IconThemeData>((states) {
              return IconThemeData(
                color: states.contains(WidgetState.selected)
                    ? Colors.white
                    : const Color(0xFF5F6469),
                size: 21,
              );
            }),
          ),
          child: NavigationBar(
            selectedIndex: _selectedNativeNavIndex(),
            height: 72,
            labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
            onDestinationSelected: (index) {
              unawaited(_openNativeNavIndex(index));
            },
            destinations: [
              for (final item in const [
                (Icons.search, 'Keşfet'),
                (Icons.favorite_border, 'Favoriler'),
                (Icons.my_location, 'Yakın'),
                (Icons.map_outlined, 'Seçkiler'),
                (Icons.person_outline, 'Profil'),
              ])
                NavigationDestination(
                  icon: _elegantNavChip(item.$1, false),
                  selectedIcon: _elegantNavChip(item.$1, true),
                  label: item.$2,
                ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _loadingWatchdog?.cancel();
    _nearbyLocationFallback?.cancel();
    _connectivitySub.cancel();
    super.dispose();
  }
}

class NativeFavoritesView extends StatefulWidget {
  final ValueChanged<Map<String, dynamic>> onOpenVenue;

  const NativeFavoritesView({super.key, required this.onOpenVenue});

  @override
  State<NativeFavoritesView> createState() => _NativeFavoritesViewState();
}

class _NativeFavoritesViewState extends State<NativeFavoritesView> {
  late Future<List<Map<String, dynamic>>> _favoritesFuture;

  @override
  void initState() {
    super.initState();
    _favoritesFuture = _loadFavorites();
  }

  Future<List<Map<String, dynamic>>> _loadFavorites() async {
    final prefs = await SharedPreferences.getInstance();
    final email = (prefs.getString(_kLegacyAuthEmailKey) ?? '').trim();
    final client = HttpClient();
    try {
      final request = await client.getUrl(
        Uri.parse('$kLiveUrl/api/mvp/favorites'),
      );
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (email.isNotEmpty) {
        request.headers.set('X-Aramabul-Auth-Email', email);
      }
      final response = await request.close().timeout(
        const Duration(seconds: 8),
      );
      final body = await response.transform(utf8.decoder).join();
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw HttpException('Favoriler yüklenemedi: ${response.statusCode}');
      }
      final payload = jsonDecode(body) as Map<String, dynamic>;
      final items = payload['items'];
      if (items is! List) return const [];
      return items
          .whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item))
          .toList();
    } finally {
      client.close();
    }
  }

  Future<void> _refresh() async {
    setState(() {
      _favoritesFuture = _loadFavorites();
    });
    await _favoritesFuture;
  }

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: Colors.white,
      child: SafeArea(
        top: false,
        child: RefreshIndicator(
          onRefresh: _refresh,
          color: kAppProgressColor,
          child: FutureBuilder<List<Map<String, dynamic>>>(
            future: _favoritesFuture,
            builder: (context, snapshot) {
              final items = snapshot.data ?? const <Map<String, dynamic>>[];
              return ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(20, 20, 20, 28),
                children: [
                  const Text(
                    'Favorilerim',
                    style: TextStyle(
                      color: Color(0xFF011E3A),
                      fontSize: 26,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    snapshot.connectionState == ConnectionState.waiting
                        ? 'Favoriler getiriliyor.'
                        : '${items.length} mekan kayıtlı',
                    style: const TextStyle(
                      color: Color(0xFF627284),
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(height: 18),
                  if (snapshot.connectionState == ConnectionState.waiting)
                    const Padding(
                      padding: EdgeInsets.only(top: 80),
                      child: Center(
                        child: CircularProgressIndicator(
                          color: kAppProgressColor,
                        ),
                      ),
                    )
                  else if (snapshot.hasError)
                    _NativeFavoritesMessage(
                      title: 'Favoriler yüklenemedi',
                      message: '${snapshot.error}',
                    )
                  else if (items.isEmpty)
                    const _NativeFavoritesMessage(
                      title: 'Henüz kayıtlı mekanın yok',
                      message:
                          'Yeme-İçme ekranından mekan kaydetmeye başlayabilirsin.',
                    )
                  else
                    ...items.map(
                      (venue) => _NativeFavoriteCard(
                        venue: venue,
                        onTap: () => widget.onOpenVenue(venue),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

class _NativeFavoritesMessage extends StatelessWidget {
  final String title;
  final String message;

  const _NativeFavoritesMessage({required this.title, required this.message});

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(top: 48),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: const Color(0xFFF7FAFC),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFE1E8EF)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: const TextStyle(
              color: Color(0xFF011E3A),
              fontSize: 17,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            message,
            style: const TextStyle(
              color: Color(0xFF627284),
              fontSize: 14,
              height: 1.35,
            ),
          ),
        ],
      ),
    );
  }
}

class _NativeFavoriteCard extends StatelessWidget {
  final Map<String, dynamic> venue;
  final VoidCallback onTap;

  const _NativeFavoriteCard({required this.venue, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final name = (venue['name'] as String? ?? 'İsimsiz mekan').trim();
    final district = (venue['district'] as String? ?? '').trim();
    final neighborhood = (venue['neighborhood'] as String? ?? '').trim();
    final address = (venue['address'] as String? ?? 'Adres bilgisi bulunmuyor.')
        .trim();
    final rating = venue['rating'];
    final ratingText = rating == null
        ? ''
        : rating.toString().replaceAll('.', ',');

    return Card(
      color: Colors.white,
      elevation: 0,
      margin: const EdgeInsets.only(bottom: 12),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: const BorderSide(color: Color(0xFFE1E8EF)),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Color(0xFF011E3A),
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  if (ratingText.isNotEmpty)
                    Text(
                      ratingText,
                      style: const TextStyle(
                        color: Color(0xFF094174),
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                [
                  district,
                  neighborhood,
                ].where((part) => part.isNotEmpty).join(' / '),
                style: const TextStyle(
                  color: Color(0xFF627284),
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                address,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Color(0xFF2D3A45),
                  fontSize: 13,
                  height: 1.35,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class OfflineView extends StatelessWidget {
  final String? details;
  final VoidCallback onRetry;

  const OfflineView({super.key, required this.details, required this.onRetry});

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: Colors.white,
      child: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.wifi_off_rounded,
                  size: 42,
                  color: Color(0xFF011E3A),
                ),
                const SizedBox(height: 18),
                const Text(
                  'İnternet bağlantısı yok',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w600,
                    color: Color(0xFF011E3A),
                  ),
                ),
                const SizedBox(height: 8),
                const Text(
                  'Bağlantını kontrol edip yeniden deneyebilirsin.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 14,
                    height: 1.45,
                    color: Color(0xFF52606D),
                  ),
                ),
                if (details != null && details!.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(
                    details!,
                    textAlign: TextAlign.center,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 12,
                      color: Color(0xFF7B8794),
                    ),
                  ),
                ],
                const SizedBox(height: 22),
                FilledButton.icon(
                  onPressed: onRetry,
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: const Text('Tekrar dene'),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(152, 44),
                    backgroundColor: const Color(0xFF011E3A),
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(6),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

Widget _elegantNavChip(IconData icon, bool selected) {
  return Container(
    width: 34,
    height: 34,
    alignment: Alignment.center,
    decoration: BoxDecoration(
      shape: BoxShape.circle,
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: selected
            ? const [Color(0xFF367F9F), Color(0xFF124762)]
            : const [Color(0xFFF0F0F0), Color(0xFFD8D8D8)],
      ),
      boxShadow: const [
        BoxShadow(
          color: Color(0xFFB9B9B9),
          offset: Offset(3, 4),
          blurRadius: 7,
        ),
        BoxShadow(
          color: Color(0xFFF7F7F7),
          offset: Offset(-3, -3),
          blurRadius: 7,
        ),
      ],
    ),
    child: Icon(
      icon,
      size: 21,
      color: selected ? Colors.white : const Color(0xFF29495C),
    ),
  );
}
