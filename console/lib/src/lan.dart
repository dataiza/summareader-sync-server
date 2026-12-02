import 'dart:io';

import '../screens/addresses.dart';

/// Whether this is one of the address blocks reserved for private networks —
/// the ones a phone in the same house can reach and the wider internet cannot.
bool privateV4(InternetAddress address) {
  if (address.type != InternetAddressType.IPv4) return false;
  final parts = address.address.split('.').map(int.parse).toList();
  if (parts.length != 4) return false;
  return parts[0] == 10 ||
      (parts[0] == 172 && parts[1] >= 16 && parts[1] < 32) ||
      (parts[0] == 192 && parts[1] == 168);
}

/// Every private IPv4 this machine answers on, likeliest first.
///
/// A desktop with Docker or a VM manager installed has several, and only some
/// of them lead anywhere a phone can follow. The virtual ones are sorted to
/// the back rather than dropped, because somebody running this inside a
/// container may well need the one on the bridge — but nobody should be handed
/// it first.
Future<List<LanAddr>> lanAddrs() async {
  final List<LanAddr> found = [];
  try {
    final interfaces = await NetworkInterface.list(
      includeLoopback: false,
      type: InternetAddressType.IPv4,
    );
    for (final iface in interfaces) {
      for (final address in iface.addresses) {
        if (privateV4(address)) found.add(LanAddr(address.address, iface.name));
      }
    }
  } on OSError {
    // A machine with no networking at all still has a console worth opening;
    // it just has no address to offer a phone.
    return const [];
  }
  return orderLanAddrs(found);
}

/// Moves the virtual interfaces to the back, leaving the order the system gave
/// everything else — that order is the machine's own opinion about which
/// network matters, and this has no better one.
List<LanAddr> orderLanAddrs(List<LanAddr> addrs) => [
  ...addrs.where((a) => !virtualIface(a.iface)),
  ...addrs.where((a) => virtualIface(a.iface)),
];

/// Recognises the interfaces that exist for software on this machine to talk
/// to itself. Named by prefix because that is how the tools that create them
/// name them, and a phone can reach none of them. Kubernetes and its network
/// plugins make several of their own.
bool virtualIface(String name) => const [
  'docker',
  'br-',
  'bridge',
  'veth',
  'virbr',
  'vboxnet',
  'vmnet',
  'tun',
  'tap',
  'k8s-',
  'cni',
  'flannel',
  'cali',
].any(name.startsWith);
