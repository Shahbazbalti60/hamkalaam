import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../services/auth_service.dart';
import '../../widgets/menu_card.dart';
import '../auth/login_screen.dart';
import 'profile_screen.dart';
import 'session_history_screen.dart';
import 'recognition_screen.dart';

class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final authService = Provider.of<AuthService>(context);

    return Scaffold(
      backgroundColor: Colors.grey[50],
      appBar: AppBar(
        backgroundColor: const Color(0xFF1F3864),
        foregroundColor: Colors.white,
        title: const Text('HamKalaam', style: TextStyle(fontWeight: FontWeight.bold)),
        actions: [
          IconButton(
            icon: const Icon(Icons.logout),
            onPressed: () async {
              await authService.logout();
              if (context.mounted) {
                Navigator.pushReplacement(
                  context,
                  MaterialPageRoute(builder: (_) => const LoginScreen()),
                );
              }
            },
          ),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Welcome card
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(24),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFF1F3864), Color(0xFF2E5090)],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                borderRadius: BorderRadius.circular(20),
                boxShadow: [
                  BoxShadow(
                    color: const Color(0xFF1F3864).withOpacity(0.3),
                    blurRadius: 15,
                    offset: const Offset(0, 8),
                  ),
                ],
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 50,
                        height: 50,
                        decoration: BoxDecoration(
                          color: Colors.white.withOpacity(0.2),
                          borderRadius: BorderRadius.circular(15),
                        ),
                        child: const Icon(Icons.waving_hand, color: Colors.white, size: 28),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Welcome back,',
                              style: TextStyle(color: Colors.white.withOpacity(0.8), fontSize: 14),
                            ),
                            Text(
                              authService.userName ?? 'User',
                              style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.bold),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  Text(
                    'ہم کلام — bridging communication for the deaf community of Pakistan.',
                    style: TextStyle(color: Colors.white.withOpacity(0.85), fontSize: 13, height: 1.5),
                  ),
                ],
              ),
            ),

            const SizedBox(height: 28),

            const Text('Features', style: kHomeSectionTitleStyle),
            const SizedBox(height: kHomeSectionTitleGap),

            // PSL Recognition card
            MenuCard(
              icon: Icons.sign_language,
              title: 'PSL Recognition',
              subtitle: 'Real-time Pakistan Sign Language recognition',
              onTap: () {
                Navigator.push(context,
                  MaterialPageRoute(builder: (_) => const RecognitionScreen()));
              },
            ),

            const SizedBox(height: kMenuCardGap),

            MenuCard(
              icon: Icons.history,
              title: 'Session History',
              subtitle: 'View your past signing sessions and generated sentences',
              onTap: () {
                Navigator.push(context,
                  MaterialPageRoute(builder: (_) => const SessionHistoryScreen()));
              },
            ),

            const SizedBox(height: kMenuCardGap),

            MenuCard(
              icon: Icons.person_outline,
              title: 'My Profile',
              subtitle: 'Manage your account and preferences',
              onTap: () {
                Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const ProfileScreen()),
                );
              },
            ),

          ],
        ),
      ),
    );
  }
}
