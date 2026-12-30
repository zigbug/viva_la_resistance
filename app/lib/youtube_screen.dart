import 'dart:async';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

import 'vpn_controller.dart';

const _mobileYouTubeUrl = 'https://m.youtube.com/';
const _desktopYouTubeUrl = 'https://www.youtube.com/';

// Clean Chrome user agents without the WebView `wv`/`Version/4.0` markers.
// Google Sign-In rejects embedded WebViews with the default WebView UA
// ("This browser or app may not be secure").
const _mobileUserAgent =
    'Mozilla/5.0 (Linux; Android 13; Pixel 7 Build/TQ3A.230805.001) '
    'AppleWebKit/537.36 (KHTML, like Gecko) '
    'Chrome/126.0.0.0 Mobile Safari/537.36';
const _desktopUserAgent =
    'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36';

enum _YouTubeMenuAction { home, version, login, logout }

/// In-app YouTube browser.
///
/// Uses Android WebView with persistent cookies/local storage, so the Google
/// account stays signed in between app launches. The WebView uses the same
/// device network as the rest of the app, therefore after connecting the VPN
/// all requests go through the sing-box tunnel.
class YouTubeScreen extends StatefulWidget {
  const YouTubeScreen({super.key, required this.controller});

  final VpnController controller;

  @override
  State<YouTubeScreen> createState() => _YouTubeScreenState();
}

class _YouTubeScreenState extends State<YouTubeScreen> {
  late final WebViewController _webViewController;
  late final WebViewCookieManager _cookieManager;

  bool _desktopSite = false;
  bool _loading = true;
  int _progress = 0;
  bool _canGoBack = false;
  String? _error;
  bool _wasVpnRunning = false;

  String get _startUrl => _desktopSite ? _desktopYouTubeUrl : _mobileYouTubeUrl;

  String get _userAgent => _desktopSite ? _desktopUserAgent : _mobileUserAgent;

  @override
  void initState() {
    super.initState();
    _wasVpnRunning = widget.controller.isRunning;
    widget.controller.addListener(_onControllerChanged);
    _cookieManager = WebViewCookieManager();
    _webViewController = WebViewController();
    unawaited(_setupWebView());
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    super.dispose();
  }

  Future<void> _setupWebView() async {
    try {
      await _webViewController.setJavaScriptMode(JavaScriptMode.unrestricted);
      await _webViewController.setBackgroundColor(const Color(0xFF0F0F0F));
      await _webViewController.setUserAgent(_userAgent);
      await _webViewController.setNavigationDelegate(
        NavigationDelegate(
          onProgress: (progress) {
            if (!mounted) return;
            setState(() => _progress = progress);
          },
          onPageStarted: (url) {
            if (!mounted) return;
            setState(() {
              _loading = true;
              _error = null;
            });
            unawaited(_updateCanGoBack());
          },
          onPageFinished: (url) {
            if (!mounted) return;
            setState(() => _loading = false);
            unawaited(_updateCanGoBack());
          },
          onUrlChange: (change) {
            unawaited(_updateCanGoBack());
          },
          onWebResourceError: (error) {
            if (error.isForMainFrame == false) return;
            if (!mounted) return;
            setState(() {
              _loading = false;
              _error = error.description;
            });
          },
          onNavigationRequest: (request) {
            // Keep the YouTube/Google login flow inside the WebView.
            final uri = Uri.tryParse(request.url);
            final scheme = uri?.scheme.toLowerCase();
            if (scheme == 'http' ||
                scheme == 'https' ||
                scheme == 'about' ||
                scheme == 'data' ||
                scheme == 'blob') {
              return NavigationDecision.navigate;
            }
            return NavigationDecision.prevent;
          },
        ),
      );

      final platform = _webViewController.platform;
      if (platform is AndroidWebViewController) {
        // Allow inline video playback, third-party Google cookies and a
        // normal mobile/desktop viewport.
        await platform.setMediaPlaybackRequiresUserGesture(false);
        await platform.setUseWideViewPort(true);
        await platform.setAllowFileAccess(false);
        await platform.setMixedContentMode(MixedContentMode.neverAllow);
        final cookiePlatform = _cookieManager.platform;
        if (cookiePlatform is AndroidWebViewCookieManager) {
          await cookiePlatform.setAcceptThirdPartyCookies(platform, true);
        }
      }

      await _webViewController.loadRequest(Uri.parse(_startUrl));
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'Не удалось запустить WebView: $error';
      });
    }
  }

  Future<void> _updateCanGoBack() async {
    try {
      final canGoBack = await _webViewController.canGoBack();
      if (!mounted || canGoBack == _canGoBack) return;
      setState(() => _canGoBack = canGoBack);
    } catch (_) {
      // Controller may not be attached yet.
    }
  }

  void _onControllerChanged() {
    final isRunning = widget.controller.isRunning;
    if (isRunning && !_wasVpnRunning) {
      _wasVpnRunning = isRunning;
      if (mounted) setState(() {});
      // Reload the current page so it is fetched through the fresh tunnel
      // instead of reusing direct connections opened before VPN was on.
      unawaited(_webViewController.reload().catchError((_) {}));
      return;
    }
    _wasVpnRunning = isRunning;
    if (mounted) setState(() {});
  }

  Future<void> _handleBack() async {
    try {
      if (await _webViewController.canGoBack()) {
        await _webViewController.goBack();
        return;
      }
    } catch (_) {
      // Fall through to closing the screen.
    }
    if (mounted) Navigator.of(context).pop();
  }

  Future<void> _reload() async {
    setState(() {
      _error = null;
      _loading = true;
    });
    try {
      await _webViewController.reload();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$error';
      });
    }
  }

  Future<void> _openHome() async {
    setState(() {
      _error = null;
      _loading = true;
    });
    try {
      await _webViewController.loadRequest(Uri.parse(_startUrl));
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$error';
      });
    }
  }

  Future<void> _openLogin() async {
    final continueUrl = Uri.encodeComponent(_startUrl);
    setState(() {
      _error = null;
      _loading = true;
    });
    try {
      await _webViewController.loadRequest(
        Uri.parse(
          'https://accounts.google.com/ServiceLogin'
          '?service=youtube&continue=$continueUrl',
        ),
      );
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$error';
      });
    }
  }

  Future<void> _toggleSiteVersion() async {
    setState(() {
      _desktopSite = !_desktopSite;
      _error = null;
      _loading = true;
    });
    try {
      await _webViewController.setUserAgent(_userAgent);
      await _webViewController.loadRequest(Uri.parse(_startUrl));
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$error';
      });
    }
  }

  Future<void> _logout() async {
    try {
      await _webViewController.runJavaScript(
        'try { localStorage.clear(); sessionStorage.clear(); } catch (e) {}',
      );
    } catch (_) {
      // Ignore JS errors on a page that cannot access storage.
    }
    try {
      await _cookieManager.clearCookies();
      await _webViewController.clearCache();
    } catch (_) {
      // Best effort; still reload the page below.
    }
    await _openHome();
  }

  Future<void> _handleMenu(_YouTubeMenuAction action) async {
    switch (action) {
      case _YouTubeMenuAction.home:
        await _openHome();
      case _YouTubeMenuAction.version:
        await _toggleSiteVersion();
      case _YouTubeMenuAction.login:
        await _openLogin();
      case _YouTubeMenuAction.logout:
        await _logout();
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_handleBack());
      },
      child: Scaffold(
        appBar: AppBar(
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            tooltip: 'Назад',
            onPressed: () => unawaited(_handleBack()),
          ),
          title: const Text('YouTube'),
          actions: [
            if (widget.controller.isRunning)
              const Padding(
                padding: EdgeInsets.only(right: 4),
                child: Tooltip(
                  message: 'VPN подключён — трафик идёт через сервер',
                  child: Icon(Icons.lock_outline, size: 20),
                ),
              ),
            IconButton(
              tooltip: 'Обновить',
              onPressed: () => unawaited(_reload()),
              icon: const Icon(Icons.refresh),
            ),
            PopupMenuButton<_YouTubeMenuAction>(
              tooltip: 'Меню',
              onSelected: (action) => unawaited(_handleMenu(action)),
              itemBuilder: (context) => [
                const PopupMenuItem(
                  value: _YouTubeMenuAction.home,
                  child: Text('На главную YouTube'),
                ),
                PopupMenuItem(
                  value: _YouTubeMenuAction.version,
                  child: Text(
                    _desktopSite
                        ? 'Мобильная версия сайта'
                        : 'Полная версия сайта',
                  ),
                ),
                const PopupMenuItem(
                  value: _YouTubeMenuAction.login,
                  child: Text('Войти в аккаунт Google'),
                ),
                const PopupMenuItem(
                  value: _YouTubeMenuAction.logout,
                  child: Text('Выйти / очистить данные'),
                ),
              ],
            ),
          ],
        ),
        body: Column(
          children: [
            if (!widget.controller.isRunning)
              _VpnBanner(controller: widget.controller),
            if (_loading)
              LinearProgressIndicator(
                value: _progress > 0 ? _progress / 100 : null,
              ),
            Expanded(
              child: Stack(
                children: [
                  WebViewWidget(controller: _webViewController),
                  if (_error != null)
                    Positioned.fill(
                      child: _ErrorOverlay(
                        message: _error!,
                        onRetry: () => unawaited(_reload()),
                        onHome: () => unawaited(_openHome()),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _VpnBanner extends StatelessWidget {
  const _VpnBanner({required this.controller});

  final VpnController controller;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final busy = controller.isBusy;
    return Material(
      color: scheme.errorContainer,
      child: SafeArea(
        top: false,
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
          child: Row(
            children: [
              Icon(
                busy ? Icons.sync : Icons.vpn_key_off_outlined,
                size: 20,
                color: scheme.onErrorContainer,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  busy
                      ? 'Подключение к серверу…'
                      : 'VPN не подключён. Подключите его, чтобы трафик YouTube шёл через сервер.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onErrorContainer,
                  ),
                ),
              ),
              TextButton(
                onPressed: busy ? null : () => unawaited(controller.toggle()),
                child: Text(
                  'Подключить',
                  style: TextStyle(color: scheme.onErrorContainer),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ErrorOverlay extends StatelessWidget {
  const _ErrorOverlay({
    required this.message,
    required this.onRetry,
    required this.onHome,
  });

  final String message;
  final VoidCallback onRetry;
  final VoidCallback onHome;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return ColoredBox(
      color: const Color(0xFF101412),
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.error_outline, size: 48, color: scheme.error),
                const SizedBox(height: 12),
                Text(
                  'Не удалось загрузить YouTube',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.titleMedium,
                ),
                const SizedBox(height: 8),
                Text(
                  message,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 16),
                FilledButton.icon(
                  onPressed: onRetry,
                  icon: const Icon(Icons.refresh),
                  label: const Text('Повторить'),
                ),
                const SizedBox(height: 8),
                OutlinedButton(
                  onPressed: onHome,
                  child: const Text('Открыть главную YouTube'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
