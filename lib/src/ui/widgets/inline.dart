import 'package:collection/collection.dart';
import 'package:flutter/material.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/inline/inline_content.dart';
import 'package:gravity_sdk/src/utils/identity_version.dart';
import 'package:gravity_sdk/src/utils/inline_content_owner.dart';
import 'package:gravity_sdk/src/utils/inline_content_loader.dart';
import 'package:gravity_sdk/src/utils/request_value.dart';

class GravityInlineWidget extends StatefulWidget {
  final String selector;
  final String? placeholderId;
  final double? width;
  final double? height;
  final PageContext pageContext;
  final bool showLoading;
  final Widget? loadingWidget;
  final Color? backgroundColor;
  final VoidCallback? onLoaded;
  final List<RtRule>? rules;

  const GravityInlineWidget({
    super.key,
    required this.selector,
    this.placeholderId,
    this.width,
    this.height,
    required this.pageContext,
    this.showLoading = true,
    this.loadingWidget,
    this.backgroundColor,
    this.onLoaded,
    this.rules,
  });

  @override
  State<GravityInlineWidget> createState() => _GravityInlineWidgetState();
}

class _GravityInlineWidgetState extends State<GravityInlineWidget> {
  bool isLoading = true;
  bool isFailure = false;

  CampaignContent? content;
  Campaign? campaign;
  InlineListImpressionState? _impressionState;

  late Object? _requestValue;
  int _loadRevision = 0;
  int _identity = IdentityVersion.inlineCurrent;
  InlineContentOwner? _owner;

  @override
  void initState() {
    super.initState();
    _requestValue = _snapshotRequest();
    IdentityVersion.addListener(_identityChanged);
    _loadContent();
  }

  void _identityChanged() {
    if (!mounted || _identity == IdentityVersion.inlineCurrent) return;
    _identity = IdentityVersion.inlineCurrent;
    _owner?.invalidate();
    final revision = ++_loadRevision;
    // resetUser installs its session reset barrier after notifying listeners.
    Future.microtask(() {
      if (!mounted || revision != _loadRevision) return;
      setState(() {
        content = null;
        campaign = null;
        _impressionState = null;
        isLoading = true;
        isFailure = false;
      });
      _loadContent();
    });
  }

  @override
  void dispose() {
    _owner?.invalidate();
    IdentityVersion.removeListener(_identityChanged);
    _loadRevision++;
    super.dispose();
  }

  Object? _snapshotRequest() => snapshotRequestValue({
    'selector': widget.selector,
    'placeholderId': widget.placeholderId,
    'rules': widget.rules,
    'pageContext': widget.pageContext,
  });

  @override
  void didUpdateWidget(covariant GravityInlineWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = _snapshotRequest();
    if (const DeepCollectionEquality().equals(next, _requestValue)) return;
    _requestValue = next;
    _owner?.invalidate();
    content = null;
    campaign = null;
    _impressionState = null;
    isLoading = true;
    isFailure = false;
    _loadContent();
  }

  void _loadContent() async {
    final revision = ++_loadRevision;
    final identityVersion = IdentityVersion.inlineCurrent;
    final session = GravitySDK.instance.user?.ses;
    // Without content for an earlier session, ask again for the current one.
    void fail() => session == GravitySDK.instance.user?.ses ? _setFailureState() : _loadContent();
    try {
      final response = await loadInlineContent(
        placeholderId: widget.placeholderId,
        selector: widget.selector,
        pageContext: widget.pageContext,
        rules: widget.rules,
        isCurrent: () => mounted && revision == _loadRevision,
      );

      if (!mounted || revision != _loadRevision) return;

      // The user changed while this was loading: the answer is someone
      // else's content. Ask again for the user the app has now.
      if (identityVersion != IdentityVersion.inlineCurrent) {
        if (mounted) _loadContent();
        return;
      }

      final campaign = response.data.firstOrNull;
      if (campaign == null) {
        fail();
        return;
      }

      final allContents = campaign.payload.expand((payload) => payload.contents).toList();

      if (allContents.isEmpty) {
        fail();
        return;
      }

      final selectedContent = _selectContent(allContents);
      if (selectedContent == null) {
        fail();
        return;
      }

      if (!_isContentValid(selectedContent)) {
        fail();
        return;
      }

      if (!mounted) return;
      _owner = InlineContentOwner()..bind(selectedContent);
      setState(() {
        content = selectedContent;
        this.campaign = campaign;
        _impressionState = InlineListImpressionState();
        isLoading = false;
      });
      widget.onLoaded?.call();
    } catch (e, stackTrace) {
      if (!mounted || revision != _loadRevision) return;
      // The request was made for a user or session that is gone by now; its
      // failure says nothing about the content of the current one.
      if (identityVersion != IdentityVersion.inlineCurrent || session != GravitySDK.instance.user?.ses) {
        if (mounted) _loadContent();
        return;
      }
      ErrorReporter.instance.report(
        message: ErrorReporter.messageForError(e),
        level: 'error',
        section: 'GravityInlineWidget._loadContent',
        stacktrace: stackTrace.toString(),
        extra: {'selector': widget.selector},
        tags: {'category': 'ui'},
        cause: e,
      );
      _setFailureState();
    }
  }

  /// Select content based on placeholderId.
  ///
  /// If placeholderId is provided, returns content with matching placeholderId.
  /// If placeholderId is not provided, returns content without placeholderId.
  CampaignContent? _selectContent(List<CampaignContent> contents) {
    if (widget.placeholderId != null) {
      return contents
          .where((content) => content.placeholderId == widget.placeholderId && content.step == null)
          .firstOrNull;
    }

    return contents.where((content) => content.placeholderId == null && content.step == null).firstOrNull;
  }

  /// Validate if content should be rendered.
  ///
  /// Returns false if content has products but no slots (empty product list).
  bool _isContentValid(CampaignContent content) {
    if (content.products == null) return true;

    final slots = content.products!.slots;
    return slots != null && slots.isNotEmpty;
  }

  void _setFailureState() {
    if (!mounted) return;
    setState(() {
      isLoading = false;
      isFailure = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (isFailure) {
      return SizedBox.shrink();
    }

    Widget? child;

    if (isLoading) {
      if (widget.showLoading) {
        child = widget.loadingWidget ?? Center(child: CircularProgressIndicator());
      }
      if (widget.backgroundColor != null) {
        child = Container(
          color: widget.backgroundColor,
          child: child,
        );
      }
    } else if (content != null && campaign != null) {
      child = InlineContent(
        key: ObjectKey(content),
        content: content!,
        campaign: campaign!,
        listImpressionState: _impressionState,
      );
    }

    if (widget.width != null || widget.height != null) {
      child = SizedBox(
        width: widget.width,
        height: widget.height,
        child: child,
      );
    }

    return child ?? SizedBox.shrink();
  }
}
