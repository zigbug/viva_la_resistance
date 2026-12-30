import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:viva_la_resistance/app_config.dart';
import 'package:viva_la_resistance/config_builder.dart';

AppConfig _config() {
  return AppConfig.fromJson({
    'name': 'Test',
    'address': '203.0.113.10',
    'port': 443,
    'uuid': '00000000-0000-0000-0000-000000000000',
    'flow': 'xtls-rprx-vision',
    'server_name': 'vpn.example.com',
    'reality_public_key': 'PUBLIC_KEY_PLACEHOLDER',
    'reality_short_id': '0123456789abcdef',
  });
}

void main() {
  test('domain mode uses rule sets and directs everything else', () {
    final content = ConfigBuilder.build(
      config: _config(),
      services: {ServiceId.youtube, ServiceId.instagram},
      mode: TunnelMode.domains,
      workingPath: '/tmp/engine/working',
    );
    final root = jsonDecode(content) as Map<String, dynamic>;

    final outbound = (root['outbounds'] as List).first as Map;
    expect(outbound['type'], 'vless');
    expect((outbound['tls'] as Map)['reality'], isA<Map>());

    final route = root['route'] as Map;
    expect(route['final'], 'direct');

    // Sniff MUST precede hijack-dns: otherwise DNS queries to the TUN
    // gateway (172.19.0.2:53) leak to 'direct' via ip_is_private and the
    // selected domains never resolve through the proxy.
    final rules = (route['rules'] as List).cast<Map>();
    expect(rules[0]['action'], 'sniff');
    expect(rules[1]['protocol'], 'dns');
    expect(rules[1]['action'], 'hijack-dns');

    final quicReject = rules.firstWhere(
      (r) => r['protocol'] == 'quic' && r['action'] == 'reject',
    );
    expect(quicReject['rule_set'], contains('geosite-youtube'));

    final proxyRule = rules.firstWhere(
      (r) =>
          r['outbound'] == 'proxy' &&
          r['rule_set'] is List &&
          (r['rule_set'] as List).contains('geosite-youtube'),
    );
    expect(proxyRule['rule_set'], contains('geosite-instagram'));

    // Google login/static hosts for in-app YouTube must also go via proxy
    // when the YouTube service is enabled in domain mode.
    final authProxyRule = rules.firstWhere(
      (r) =>
          r['outbound'] == 'proxy' &&
          r['domain_suffix'] is List &&
          (r['domain_suffix'] as List).contains('google.com'),
    );
    expect(authProxyRule['domain_suffix'], contains('gstatic.com'));
    expect(
      rules.any(
        (r) =>
            r['protocol'] == 'quic' &&
            r['action'] == 'reject' &&
            r['domain_suffix'] is List &&
            (r['domain_suffix'] as List).contains('google.com'),
      ),
      isTrue,
    );

    final ruleSets = (route['rule_set'] as List).cast<Map>();
    expect(ruleSets.map((item) => item['tag']), [
      'geosite-youtube',
      'geosite-instagram',
    ]);
    expect(
      ruleSets.first['path'],
      p.join('/tmp/engine/working', 'rule-sets', 'geosite-youtube.srs'),
    );

    final dns = root['dns'] as Map<String, dynamic>;
    // Stealth: avoid leaking unrelated DNS in plaintext; proxy is final.
    expect(dns['final'], 'dns-proxy');
    final dnsRules = (dns['rules'] as List).cast<Map>();
    expect(dnsRules.any((r) => r['rule_set'] == 'geosite-youtube'), isTrue);
    expect(
      dnsRules.any(
        (r) =>
            r['server'] == 'dns-proxy' &&
            r['domain_suffix'] is List &&
            (r['domain_suffix'] as List).contains('google.com'),
      ),
      isTrue,
    );

    final inbound = (root['inbounds'] as List).first as Map;
    expect(inbound['mtu'], 1400);

    // Must be absolute: a restored service may start with a different cwd.
    final cache = (root['experimental'] as Map)['cache_file'] as Map;
    expect(cache['path'], p.join('/tmp/engine/working', 'cache.db'));
  });

  test('core logs can be enabled explicitly', () {
    final content = ConfigBuilder.build(
      config: _config(),
      services: {ServiceId.youtube},
      mode: TunnelMode.apps,
      workingPath: '/tmp/engine/working',
      enableCoreLogs: true,
    );
    final root = jsonDecode(content) as Map<String, dynamic>;
    final log = root['log'] as Map<String, dynamic>;
    expect(log['level'], 'debug');
    expect(log['disabled'], isNull);
  });

  test('app mode proxies all traffic and has no rule sets', () {
    final content = ConfigBuilder.build(
      config: _config(),
      services: {ServiceId.youtube},
      mode: TunnelMode.apps,
      workingPath: '/tmp/engine/working',
    );
    final root = jsonDecode(content) as Map<String, dynamic>;
    final route = root['route'] as Map;

    expect(route['final'], 'proxy');
    expect(route.containsKey('rule_set'), isFalse);
    expect((root['dns'] as Map)['final'], 'dns-proxy');
    expect((root['log'] as Map)['disabled'], isTrue);
  });
}
