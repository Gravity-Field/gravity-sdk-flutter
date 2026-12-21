import 'package:collection/collection.dart';
import 'package:flutter/material.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/ui/delivery_methods/inline/inline_content.dart';
import 'package:gravity_sdk/src/utils/identity_version.dart';
import 'package:gravity_sdk/src/utils/inline_content_owner.dart';
import 'package:gravity_sdk/src/utils/inline_content_loader.dart';
import 'package:gravity_sdk/src/utils/request_value.dart';

class GravityInlineListWidget extends StatefulWidget {
  final String group;
  final double? height;
  final PageContext pageContext;
  final bool showLoading;
  final Widget? loadingWidget;
  final bool showIndicator;
  final Color? indicatorActiveColor;
  final Color? indicatorInactiveColor;
  final List<RtRule>? rules;

  const GravityInlineListWidget({
    super.key,
    required this.group,
    this.height,
    required this.pageContext,
    this.showLoading = true,
    this.loadingWidget,
    this.showIndicator = true,
    this.indicatorActiveColor,
    this.indicatorInactiveColor,
    this.rules,
  });

  @override
  State<GravityInlineListWidget> createState() => _GravityInlineListWidgetState();
}

class _GravityInlineListWidgetState extends State<GravityInlineListWidget> {
  bool isLoading = true;
  bool isFailure = false;

  List<_CampaignItem> items = [];
  int currentPage = 0;
  late final PageController _pageController;

  late Object? _requestValue;
  int _loadRevision = 0;
  int _identity = IdentityVersion.inlineCurrent;
  InlineContentOwner? _owner;

  @override
  void initState() {
    super.initState();
    _pageController = PageController(keepPage: false);
    _requestValue = _snapshotRequest();
    IdentityVersion.addListener(_identityChanged);
    _loadContent();
  }

  void _identityChanged() {
    if (!mounted || _identity == IdentityVersion.inlineCurrent) return;
    _identity = IdentityVersion.inlineCurrent;
    _owner?.invalidate();
    final revision = ++_loadRevision;
    Future.microtask(() {
      if (!mounted || revision != _loadRevision) return;
      setState(() {
        items = [];
        currentPage = 0;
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
    _pageController.dispose();
    super.dispose();
  }

  Object? _snapshotRequest() => snapshotRequestValue({
    'group': widget.group,
    'rules': widget.rules,
    'pageContext': widget.pageContext,
  });

  @override
  void didUpdateWidget(covariant GravityInlineListWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = _snapshotRequest();
    if (const DeepCollectionEquality().equals(next, _requestValue)) return;
    _requestValue = next;
    _owner?.invalidate();
    items = [];
    currentPage = 0;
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
        group: widget.group,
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

      final loadedItems = <_CampaignItem>[];

      for (final campaign in response.data) {
        final allContents =
            campaign.payload.expand((payload) => payload.contents).where((c) => c.step == null).toList();

        for (final content in allContents) {
          if (_isContentValid(content)) {
            loadedItems.add(_CampaignItem(campaign: campaign, content: content));
          }
        }
      }

      if (loadedItems.isEmpty) {
        fail();
        return;
      }

      loadedItems.sort((a, b) {
        final indexA = a.content.variables.index ?? 0;
        final indexB = b.content.variables.index ?? 0;
        return indexA.compareTo(indexB);
      });

      if (!mounted) return;
      _owner = InlineContentOwner();
      for (final item in loadedItems) { _owner!.bind(item.content); }
      setState(() {
        currentPage = 0;
        items = loadedItems;
        isLoading = false;
      });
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
        section: 'GravityInlineListWidget._loadContent',
        stacktrace: stackTrace.toString(),
        extra: {'group': widget.group},
        tags: {'category': 'ui'},
        cause: e,
      );
      _setFailureState();
    }
  }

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
      return const SizedBox.shrink();
    }

    if (isLoading && widget.showLoading) {
      return SizedBox(
        height: widget.height ?? 200,
        child: widget.loadingWidget ?? const Center(child: CircularProgressIndicator()),
      );
    }

    if (items.isEmpty) {
      return const SizedBox.shrink();
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          height: widget.height ?? 200,
          child: PageView.builder(
            key: ObjectKey(items),
            controller: _pageController,
            itemCount: items.length,
            onPageChanged: (index) {
              setState(() {
                currentPage = index;
              });
            },
            itemBuilder: (context, index) {
              final item = items[index];
              return InlineContent(
                key: ObjectKey(item),
                content: item.content,
                campaign: item.campaign,
                listImpressionState: item.impressionState,
              );
            },
          ),
        ),
        if (widget.showIndicator && items.length > 1)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: _PageIndicator(
              count: items.length,
              currentIndex: currentPage,
              activeColor: widget.indicatorActiveColor ?? Theme.of(context).primaryColor,
              inactiveColor: widget.indicatorInactiveColor ?? Colors.grey.shade300,
            ),
          ),
      ],
    );
  }
}

class _CampaignItem {
  final impressionState = InlineListImpressionState();
  final Campaign campaign;
  final CampaignContent content;

  _CampaignItem({required this.campaign, required this.content});
}

class _PageIndicator extends StatelessWidget {
  final int count;
  final int currentIndex;
  final Color activeColor;
  final Color inactiveColor;

  const _PageIndicator({
    required this.count,
    required this.currentIndex,
    required this.activeColor,
    required this.inactiveColor,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: List.generate(count, (index) {
        final isActive = index == currentIndex;
        return AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          margin: const EdgeInsets.symmetric(horizontal: 4),
          width: isActive ? 24 : 8,
          height: 8,
          decoration: BoxDecoration(
            color: isActive ? activeColor : inactiveColor,
            borderRadius: BorderRadius.circular(4),
          ),
        );
      }),
    );
  }
}
