import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'services/detector_flags.dart';
import 'package:hamkalaam/config/app_config.dart';
import 'package:provider/provider.dart';
import 'package:hamkalaam/config/app_config.dart';
import 'screens/auth/splash_screen.dart';
import 'package:hamkalaam/config/app_config.dart';
import 'services/auth_service.dart';
import 'package:hamkalaam/config/app_config.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // The native detector turns its camera pictures upright for portrait only.
  if (kUseNativeDetector) {
    await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  }
  await AppConfig.load();
  runApp(
    ChangeNotifierProvider(
      create: (context) => AuthService(),
      child: const HamKalaamApp(),
    ),
  );
}

class HamKalaamApp extends StatelessWidget {
  const HamKalaamApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'HamKalaam',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF1F3864),
          primary: const Color(0xFF1F3864),
          secondary: const Color(0xFF2E5090),
        ),
        fontFamily: 'Roboto',
        useMaterial3: true,
        inputDecorationTheme: InputDecorationTheme(
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 16,
            vertical: 16,
          ),
        ),
        elevatedButtonTheme: ElevatedButtonThemeData(
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFF1F3864),
            foregroundColor: Colors.white,
            minimumSize: const Size(double.infinity, 52),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
          ),
        ),
      ),
      home: const SplashScreen(),
    );
  }
}