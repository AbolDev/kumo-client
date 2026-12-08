import 'package:flutter/material.dart';

import '../l10n/extra.dart';
import '../l10n/strings.dart';
import '../state/app_state.dart';
import '../widgets/option_tile.dart' show MenuTile, SettingsCard, SettingsScaffold;
import 'logs_page.dart';
import 'clean_ip_page.dart';
import 'dns_leak_page.dart';
import 'my_ip_page.dart';
import 'service_test_page.dart';
import 'speed_test_page.dart';
import 'troubleshoot_page.dart';
import 'tune_page.dart';

/// The tools of the app, each with a line about what it does: what the internet sees of the user, a check
/// for leaks, the services, the best settings for the network and clean addresses.
class ToolsPage extends StatelessWidget {
  const ToolsPage({super.key, required this.state});

  final AppState state;

  Widget _tile(BuildContext context, int tone, IconData icon, String title, String text, String route,
          Widget Function() page) =>
      MenuTile(
        icon: icon,
        title: title,
        subtitle: text,
        tone: tone,
        onTap: () => Navigator.push(
          context,
          MaterialPageRoute<void>(settings: RouteSettings(name: route), builder: (_) => page()),
        ),
      );

  @override
  Widget build(BuildContext context) => SettingsScaffold(
        title: tr(context, 'toolsTitle'),
        children: [
          const SizedBox(height: 4),
          SettingsCard(dividerIndent: 72, children: [
            _tile(context, 0, Icons.my_location, tr(context, 'menuMyIp'), tr(context, 'toolsMyIpDesc'), '/MyIpPage',
                () => MyIpPage(state: state)),
            _tile(context, 1, Icons.dns_outlined, tr(context, 'menuDnsLeak'), tr(context, 'toolsDnsLeakDesc'),
                '/DnsLeakPage', () => DnsLeakPage(state: state)),
            _tile(context, 2, Icons.public, tr(context, 'menuServices'), tr(context, 'toolsServicesDesc'),
                '/ServiceTestPage', () => ServiceTestPage(state: state)),
            _tile(context, 3, Icons.speed, tr(context, 'speedTitle'), tr(context, 'toolsSpeedDesc'), '/SpeedTestPage',
                () => SpeedTestPage(state: state)),
            _tile(context, 4, Icons.tune, tr(context, 'tuneTitle'), tr(context, 'toolsTuneDesc'), '/TunePage',
                () => TunePage(state: state)),
            _tile(context, 5, Icons.help_outline, tr(context, 'menuTroubleshoot'), tr(context, 'toolsTroubleshootDesc'),
                '/TroubleshootPage', () => TroubleshootPage(state: state)),
            _tile(context, 6, Icons.travel_explore, tr(context, 'cleanIpButton'), tr(context, 'toolsCleanIpDesc'),
                '/CleanIpPage', () => CleanIpPage(state: state)),
            _tile(context, 7, Icons.receipt_long, S.of(context).logs, tr(context, 'toolsLogsDesc'), '/LogsPage',
                () => LogsPage(state: state)),
          ]),
        ],
      );
}
