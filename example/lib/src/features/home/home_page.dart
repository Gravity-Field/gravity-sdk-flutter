import 'package:example/gen/assets.gen.dart';
import 'package:example/src/core/widgets/content_click_button.dart';
import 'package:example/src/core/widgets/event_props_button.dart';
import 'package:example/src/core/widgets/offline_queue_panel.dart';
import 'package:example/src/core/widgets/product_shimmer_loader.dart';
import 'package:example/src/core/widgets/raw_variables_view.dart';
import 'package:example/src/features/tooltip/tooltip_demo_page.dart';
import 'package:flutter/material.dart' hide Element, Container;

import 'package:gravity_sdk/gravity_sdk.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  @override
  void initState() {
    super.initState();

    GravitySDK.instance.trackView(
      context: context,
      pageContext: const PageContext(
        type: ContextType.homepage,
        data: [],
        location: 'homepage',
        attributes: {'segment': 'vip'},
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Assets.images.novasushi.image(),
        centerTitle: true,
        leading: const Icon(Icons.menu),
        actions: [
          IconButton(
            tooltip: 'Tooltip & anchors',
            icon: const Icon(Icons.chat_bubble_outline),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const TooltipDemoPage()),
            ),
          ),
          IconButton(
            onPressed: () {},
            icon: Assets.icons.search.image(
              width: 24,
              height: 24,
              color: Colors.grey,
            ),
          ),
          IconButton(
            onPressed: () {},
            icon: Assets.icons.person.image(
              width: 24,
              height: 24,
              color: Colors.grey,
            ),
          ),
        ],
      ),
      body: SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.only(bottom: 16),
          child: Column(
            children: [
              const GravityInlineWidget(
                key: Key('inline_banner'),
                selector: 'inline_banner',
                height: 174,
                pageContext: PageContext(
                  type: ContextType.homepage,
                  data: [],
                  location: 'homepage',
                ),
              ),
              const RawVariablesView(
                selector: 'inline_widget_qa',
                pageContext: PageContext(
                  type: ContextType.homepage,
                  data: [],
                  location: 'homepage',
                ),
              ),
              GravityAnchor(
                selector: 'anchor_test',
                pageContext: const PageContext(
                  type: ContextType.homepage,
                  data: [],
                  location: 'homepage',
                ),
                builder: (context, onReady) {
                  return GravityInlineWidget(
                    key: const Key('inline_widget_qa'),
                    selector: 'inline_widget_qa',
                    pageContext: const PageContext(
                      type: ContextType.homepage,
                      data: [],
                      location: 'homepage',
                    ),
                    onLoaded: onReady,
                  );
                },
              ),
              const ContentClickButton(
                selector: 'inline_widget_qa',
                pageContext: PageContext(
                  type: ContextType.homepage,
                  data: [],
                  location: 'homepage',
                ),
              ),
              const EventPropsButton(
                pageContext: PageContext(
                  type: ContextType.homepage,
                  data: [],
                  location: 'homepage',
                ),
              ),
              const OfflineQueuePanel(
                pageContext: PageContext(
                  type: ContextType.homepage,
                  data: [],
                  location: 'homepage',
                ),
              ),
              const GravityInlineWidget(
                key: Key('inline_multi_widget_qa_placeholder_1'),
                selector: 'inline_multi_widget_qa',
                placeholderId: 'placeholder_1',
                pageContext: PageContext(
                  type: ContextType.homepage,
                  data: [],
                  location: 'homepage',
                ),
                loadingWidget: ProductsShimmerLoader(),
              ),
              const GravityInlineWidget(
                key: Key('inline_banner_2'),
                selector: 'inline_banner_2',
                pageContext: PageContext(
                  type: ContextType.homepage,
                  data: [],
                  location: 'homepage',
                ),
              ),
              const GravityInlineWidget(
                key: Key('inline_multi_widget_qa_placeholder_2'),
                selector: 'inline_multi_widget_qa',
                placeholderId: 'placeholder_2',
                pageContext: PageContext(
                  type: ContextType.homepage,
                  data: [],
                  location: 'homepage',
                ),
                loadingWidget: ProductsShimmerLoader(),
              ),
              const GravityInlineWidget(
                key: Key('inline_multi_widget_qa_placeholder_3'),
                selector: 'inline_multi_widget_qa',
                placeholderId: 'placeholder_3',
                pageContext: PageContext(
                  type: ContextType.homepage,
                  data: [],
                  location: 'homepage',
                ),
                loadingWidget: ProductsShimmerLoader(),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
