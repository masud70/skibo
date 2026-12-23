/// Every wait in the protocol goes through here, so tests can run it faster.
class LinkTimes {
  final double scale;
  const LinkTimes([this.scale = 1]);

  Duration s(num seconds) => Duration(microseconds: (seconds * scale * 1000000).round());

  /// [since] is less than [seconds] ago.
  bool within(DateTime? since, num seconds) => since != null && DateTime.now().difference(since) < s(seconds);
}
