import 'package:flutter/material.dart';
import 'auth/login_page.dart';
import 'auth/signup_page.dart';
import 'home/home_page.dart';
import 'home/dashboard_page.dart';
import 'microcontrollers/pin_mapping_page.dart';
import 'network_scanner/network_scanner_page.dart';

void main() {
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'IoT Platform',
      theme: ThemeData(
        primarySwatch: Colors.blue,
        useMaterial3: true,
        // App is dark-background throughout — the default Material scrollbar
        // is a dark thumb that's nearly invisible against it. Light thumb +
        // always-visible so every scrollable page (not just this one) is easy
        // to see and grab.
        scrollbarTheme: ScrollbarThemeData(
          thumbVisibility: const WidgetStatePropertyAll(true),
          thumbColor:
              WidgetStatePropertyAll(Colors.white.withValues(alpha: .55)),
          trackColor:
              WidgetStatePropertyAll(Colors.white.withValues(alpha: .08)),
          trackBorderColor:
              WidgetStatePropertyAll(Colors.white.withValues(alpha: .08)),
          thickness: const WidgetStatePropertyAll(8),
          radius: const Radius.circular(8),
        ),
      ),
      initialRoute: '/',
      routes: {
        '/': (context) => const HomePage(),
        '/login': (context) => const LoginPage(),
        '/signup': (context) => const SignupPage(),
        '/dashboard': (context) => const DashboardPage(),
        '/microcontrollers': (context) => const PinMappingPage(),
        '/network_scanner': (context) => const NetworkScannerPage(),
      },
    );
  }
}
