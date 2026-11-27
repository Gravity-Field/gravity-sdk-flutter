class FrameParams {
  final int? duration;
  final bool durationInvalid;
  final String? rawDurationType;

  const FrameParams({
    this.duration,
    this.durationInvalid = false,
    this.rawDurationType,
  });

  factory FrameParams.fromJson(Map<String, dynamic> json) {
    final raw = json['duration'];
    if (raw == null) return const FrameParams();
    if (raw is num && raw.isFinite) {
      return FrameParams(duration: raw.toInt());
    }
    return FrameParams.invalid(raw);
  }

  /// Retain only the JSON type, never the potentially private raw value.
  factory FrameParams.invalid(Object raw) => FrameParams(
    durationInvalid: true,
    rawDurationType: switch (raw) {
      String() => 'String',
      bool() => 'bool',
      List() => 'List',
      Map() => 'Map',
      num() => 'num',
      _ => raw.runtimeType.toString(),
    },
  );
}
