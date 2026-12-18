import '../models/internal/campaign_content.dart';
import 'identity_version.dart';

/// A loaded placement can be invalidated before Flutter rebuilds its card.
class InlineContentOwner {
  final _identity = IdentityVersion.inlineCurrent;
  bool _active = true;
  static final _owners = Expando<InlineContentOwner>();

  bool get _sameIdentity => _identity == IdentityVersion.inlineCurrent;
  bool get valid => _active && _sameIdentity;
  void invalidate() => _active = false;
  void bind(CampaignContent content) => _owners[content] = this;
  static bool isCurrent(CampaignContent content) => _owners[content]?.valid ?? true;
  static bool isSameIdentity(CampaignContent content) =>
      _owners[content]?._sameIdentity ?? true;
}
