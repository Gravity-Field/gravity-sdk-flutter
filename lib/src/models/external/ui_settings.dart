/// Appearance of the texts, buttons and input fields drawn by the SDK.
class UISettings {
  const UISettings({this.fontFamily});

  /// Font family declared in the app's `pubspec.yaml`. For a font that belongs
  /// to a package use `packages/<package>/<family>`. Null keeps the app theme's font.
  final String? fontFamily;
}
