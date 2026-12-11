import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'src/host/host_back_guard.dart';
import 'src/native/nya_app.dart';
import 'src/screens/home_shell.dart';
import 'src/strings.dart';
import 'src/theme/nya_theme.dart';
import 'src/ui/navigation/session_router.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(NyaDeskPhone(app: NyaApp()));
}

class NyaDeskPhone extends StatefulWidget {
  const NyaDeskPhone({super.key, required this.app});
  final NyaApp app;

  @override
  State<NyaDeskPhone> createState() => _NyaDeskPhoneState();
}

class _NyaDeskPhoneState extends State<NyaDeskPhone> {
  final messenger = GlobalKey<ScaffoldMessengerState>();

  @override
  void initState() {
    super.initState();
    widget.app.init();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.app,
    builder: (context, _) {
      final app = widget.app;
      return MaterialApp(
        debugShowCheckedModeBanner: false,
        scaffoldMessengerKey: messenger,
        title: 'NyaDesk',
        locale: NyaStrings.localeFor(app.language),
        localeListResolutionCallback: NyaStrings.resolveLocales,
        supportedLocales: NyaStrings.supported,
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        theme: NyaTheme.create(Brightness.light),
        darkTheme: NyaTheme.create(Brightness.dark),
        themeMode: switch (app.theme) {
          'dark' => ThemeMode.dark,
          'light' => ThemeMode.light,
          _ => ThemeMode.system,
        },
        home: HostBackGuard(
          app: app,
          child: SessionRouter(
            app: app,
            messenger: messenger,
            child: NyaHomeShell(app: app),
          ),
        ),
      );
    },
  );
}
