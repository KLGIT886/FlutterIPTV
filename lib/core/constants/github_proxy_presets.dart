/// GitHub 镜像/代理预设，用于加速更新检查与下载。
///
/// 取自上游 FlutterIPTV 的 `lib/core/constants/github_proxy_presets.dart`。
class GithubProxyPreset {
  final String key;
  final String url;
  final String labelZh;
  final String labelEn;

  const GithubProxyPreset({
    required this.key,
    required this.url,
    required this.labelZh,
    required this.labelEn,
  });
}

class GithubProxyPresets {
  static const String defaultProxy = 'https://gh-proxy.org/';
  static const String direct = '';

  static const List<GithubProxyPreset> presets = [
    GithubProxyPreset(
      key: 'gh_proxy_org',
      url: 'https://gh-proxy.org/',
      labelZh: 'gh-proxy.org（默认）',
      labelEn: 'gh-proxy.org (Default)',
    ),
    GithubProxyPreset(
      key: 'edgeone_gh_proxy',
      url: 'https://edgeone.gh-proxy.org/',
      labelZh: 'edgeone.gh-proxy.org（EdgeOne）',
      labelEn: 'edgeone.gh-proxy.org (EdgeOne)',
    ),
    GithubProxyPreset(
      key: 'hk_gh_proxy',
      url: 'https://hk.gh-proxy.org/',
      labelZh: 'hk.gh-proxy.org（香港）',
      labelEn: 'hk.gh-proxy.org (Hong Kong)',
    ),
    GithubProxyPreset(
      key: 'v6_gh_proxy',
      url: 'https://v6.gh-proxy.org/',
      labelZh: 'v6.gh-proxy.org（IPv6）',
      labelEn: 'v6.gh-proxy.org (IPv6)',
    ),
    GithubProxyPreset(
      key: 'cdn_gh_proxy',
      url: 'https://cdn.gh-proxy.org/',
      labelZh: 'cdn.gh-proxy.org（CDN）',
      labelEn: 'cdn.gh-proxy.org (CDN)',
    ),
    GithubProxyPreset(
      key: 'gh_proxy_com',
      url: 'https://gh-proxy.com/',
      labelZh: 'gh-proxy.com',
      labelEn: 'gh-proxy.com',
    ),
    GithubProxyPreset(
      key: 'ghfast_top',
      url: 'https://ghfast.top/',
      labelZh: 'ghfast.top',
      labelEn: 'ghfast.top',
    ),
    GithubProxyPreset(
      key: 'wget_la',
      url: 'https://wget.la/',
      labelZh: 'wget.la',
      labelEn: 'wget.la',
    ),
    GithubProxyPreset(
      key: 'direct',
      url: direct,
      labelZh: '直连 GitHub（不使用代理）',
      labelEn: 'Direct GitHub (No Proxy)',
    ),
  ];

  static const Set<String> _githubHosts = {
    'github.com',
    'raw.githubusercontent.com',
    'objects.githubusercontent.com',
    'release-assets.githubusercontent.com',
  };

  /// 归一化代理前缀：空串表示直连，否则保证以 '/' 结尾。
  static String normalizeProxy(String? raw) {
    final trimmed = raw?.trim() ?? '';
    if (trimmed.isEmpty) return direct;
    return trimmed.endsWith('/') ? trimmed : '$trimmed/';
  }

  /// 校验自定义代理前缀（空串=直连，或合法的 http/https URL）。
  static bool isValidProxy(String? raw) {
    final normalized = normalizeProxy(raw);
    if (normalized.isEmpty) return true;
    final uri = Uri.tryParse(normalized);
    return uri != null &&
        (uri.isScheme('http') || uri.isScheme('https')) &&
        uri.host.isNotEmpty;
  }

  static GithubProxyPreset? findPresetByUrl(String value) {
    final normalized = normalizeProxy(value);
    for (final preset in presets) {
      if (preset.url == normalized) return preset;
    }
    return null;
  }

  static GithubProxyPreset? findPresetByKey(String key) {
    for (final preset in presets) {
      if (preset.key == key) return preset;
    }
    return null;
  }

  /// 去掉已有的 GitHub 镜像前缀，还原成规范的 https://github... 地址。
  static String stripProxyPrefix(String url) {
    final trimmed = url.trim();
    for (final host in _githubHosts) {
      final marker = '/https://$host/';
      final idx = trimmed.indexOf(marker);
      if (idx > 0) {
        return trimmed.substring(idx + 1);
      }
      final httpMarker = '/http://$host/';
      final httpIdx = trimmed.indexOf(httpMarker);
      if (httpIdx > 0) {
        return 'https://${trimmed.substring(httpIdx + 8)}';
      }
    }
    return trimmed;
  }

  static bool isGithubUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return false;
    return _githubHosts.contains(uri.host.toLowerCase());
  }

  /// 给规范 GitHub 地址套上代理前缀。
  static Uri applyProxy(String canonicalUrl, String proxy) {
    final normalized = normalizeProxy(proxy);
    if (normalized.isEmpty || !isGithubUrl(canonicalUrl)) {
      return Uri.parse(canonicalUrl);
    }
    return Uri.parse('$normalized$canonicalUrl');
  }

  /// 生成有序、去重的候选地址：优先 [preferredProxy]，随后是其余镜像与直连。
  /// 非 GitHub 地址（例如测试里的 localhost）原样返回。
  static List<Uri> buildCandidateUris(
    String url, {
    String? preferredProxy,
    List<String>? fallbackProxies,
  }) {
    final trimmed = url.trim();
    final canonical = stripProxyPrefix(trimmed);
    if (!isGithubUrl(canonical)) {
      return [Uri.parse(trimmed)];
    }

    final orderedProxies = <String>[
      normalizeProxy(preferredProxy ?? defaultProxy),
      if (fallbackProxies != null)
        ...fallbackProxies.map(normalizeProxy)
      else
        for (final preset in presets) preset.url,
    ];

    final seen = <String>{};
    final result = <Uri>[];
    for (final proxy in orderedProxies) {
      if (!isValidProxy(proxy)) continue;
      final candidate = applyProxy(canonical, proxy);
      if (seen.add(candidate.toString())) {
        result.add(candidate);
      }
    }
    return result;
  }
}
