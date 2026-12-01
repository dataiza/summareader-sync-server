/// One address a server could bind to or a pairing code could name, and the
/// interface it sits on.
class LanAddr {
  const LanAddr(this.ip, [this.iface = '']);

  final String ip;
  final String iface;

  /// The interface name is what makes the choice obvious to somebody who has
  /// never thought about networking: 10.10.20.1 and 172.17.0.1 look equally
  /// plausible until one of them says docker0 beside it.
  @override
  String toString() => iface.isEmpty ? ip : '$ip ($iface)';

  @override
  bool operator ==(Object other) =>
      other is LanAddr && other.ip == ip && other.iface == iface;

  @override
  int get hashCode => Object.hash(ip, iface);
}

/// Host and port, forgiving about being handed one without the other — the
/// port field in the window can be empty for a keystroke.
(String host, String port) splitBind(String addr) {
  final colon = addr.lastIndexOf(':');
  if (colon < 0) return (addr, '8099');
  final host = addr.substring(0, colon).replaceAll('[', '').replaceAll(']', '');
  return (host, addr.substring(colon + 1));
}

/// What the Address menu offers.
///
/// The two non-addresses first, because they are the two decisions: only this
/// machine, or every interface on it. Then every address the machine actually
/// answers on, which is the list the pairing dialog draws from — a bind chosen
/// here is usually chosen so that a phone can reach it.
List<LanAddr> bindHosts(String current, List<LanAddr> lan) {
  final hosts = [const LanAddr('127.0.0.1'), const LanAddr('0.0.0.0'), ...lan];
  if (hosts.any((h) => h.ip == current) || current.isEmpty) return hosts;
  // A hostname, or an address on an interface that is down: keep it rather
  // than silently rebinding a running server to something else.
  return [LanAddr(current), ...hosts];
}

/// What the pairing dialog offers, in the order it offers them.
///
/// An address someone chose goes first: that is a stated intention, not a
/// guess, and the rest of the list is guesswork by comparison. Everything the
/// machine holds still follows it, because the bind address and the address a
/// phone should dial are not always the same thing.
List<LanAddr> pairingHosts(String addr, List<LanAddr> lan) {
  final (host, _) = splitBind(addr);
  if (host.isEmpty) return lan;

  if (isLoopbackHost(host) || isUnspecifiedHost(host)) return lan;

  return [LanAddr(host), ...lan.where((h) => h.ip != host)];
}

/// Turns the address the console serves on into one the phone scanning the
/// code can actually open.
///
/// The default is loopback, and a QR saying 127.0.0.1 works on every device
/// except the one it was drawn for. So when the server is bound to loopback or
/// to everything, this reaches for the machine's own address on the local
/// network — the same address the mDNS announcement leads clients to, and what
/// SYNC_BIND names for the container. An address someone chose explicitly is
/// left alone: they know where they put it.
///
/// Empty when there is nothing a phone could reach, which the dialog says out
/// loud. A code that silently cannot work is worse than no code.
///
/// [secure] for a server with a certificate, which since card 713 is every
/// one started by a current binary.
String reachableUrl(String addr, List<LanAddr> lan, {bool secure = false}) {
  final (host, port) = splitBind(addr);
  if (host.isEmpty || port.isEmpty) return '';
  final scheme = secure ? 'https' : 'http';

  if (!isLoopbackHost(host) && !isUnspecifiedHost(host)) {
    return '$scheme://$host:$port';
  }

  if (lan.isEmpty) return '';
  return '$scheme://${lan.first.ip}:$port';
}

/// 127.0.0.0/8 and ::1. A hostname is not loopback even when it resolves to
/// it: only a literal address is read here, as `InternetAddress.tryParse` did,
/// because this code also runs in a browser, which has no resolver to ask.
bool isLoopbackHost(String host) {
  final v4 = _parseV4(host);
  if (v4 != null) return v4[0] == 127;
  // parseIPv6Address yields sixteen bytes, not eight groups.
  final v6 = _parseV6(host);
  return v6 != null && v6.take(15).every((b) => b == 0) && v6[15] == 1;
}

/// 0.0.0.0 and ::, which mean "every interface" and name none of them.
bool isUnspecifiedHost(String host) {
  final v4 = _parseV4(host);
  if (v4 != null) return v4.every((b) => b == 0);
  // parseIPv6Address yields sixteen bytes, not eight groups.
  final v6 = _parseV6(host);
  return v6 != null && v6.every((b) => b == 0);
}

List<int>? _parseV4(String host) {
  try {
    return Uri.parseIPv4Address(host);
  } on FormatException {
    return null;
  }
}

List<int>? _parseV6(String host) {
  try {
    return Uri.parseIPv6Address(host);
  } on FormatException {
    return null;
  }
}
