import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:dio/dio.dart';
import 'package:provider/provider.dart';
import '../../config/app_config.dart';
import '../../services/auth_service.dart';
import 'register_screen.dart';
import 'forgot_password_screen.dart';
import 'verify_email_screen.dart';
import '../home/home_screen.dart';
import '../home/admin_home_screen.dart';

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _formKey = GlobalKey<FormState>();
  final _emailController = TextEditingController();
  final _passwordController = TextEditingController();
  final _emailFocus = FocusNode();
  /// E-mails that signed in on this phone. Passwords are never stored here.
  static const String _emailsKey = 'saved_emails';
  List<String> _savedEmails = [];
  bool _obscurePassword = true;
  String? _errorMessage;

  /// Server icon + "Server: ..." line on this screen. Hidden: the app uses
  /// AppConfig.defaultHost. Set to true to show them again.
  static const bool _showServerSettings = false;

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((prefs) {
      if (mounted) _savedEmails = prefs.getStringList(_emailsKey) ?? [];
    });
    // Use the saved server address (if the person set one).
    AppConfig.load().then((_) {
      if (mounted) setState(() {});
    });
  }

  /// Dialog to type the server address, test it, save it or reset it.
  Future<void> _showServerDialog() async {
    final controller = TextEditingController(text: AppConfig.apiHost);
    String? result;
    bool? ok;
    bool testing = false;

    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setLocal) => AlertDialog(
          title: const Text('Server address'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'The address of the PC running the HamKalaam backend, '
                'for example 192.168.1.25 (find it with ipconfig on the PC).',
                style: TextStyle(fontSize: 12, color: Colors.grey),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: controller,
                keyboardType: TextInputType.url,
                autocorrect: false,
                decoration: const InputDecoration(
                  labelText: 'Server',
                  hintText: 'http://192.168.1.25:5000',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              if (testing)
                const Row(children: [
                  SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2)),
                  SizedBox(width: 8),
                  Text('Testing...'),
                ])
              else if (result != null)
                Text(
                  result!,
                  style: TextStyle(
                      color: ok == true ? Colors.green[700] : Colors.red[700],
                      fontSize: 13),
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () async {
                await AppConfig.reset();
                controller.text = AppConfig.apiHost;
                setLocal(() {
                  ok = true;
                  result = 'Back to the default address.';
                });
                if (mounted) setState(() {});
              },
              child: const Text('Reset'),
            ),
            TextButton(
              onPressed: testing
                  ? null
                  : () async {
                      final host = AppConfig.normalise(controller.text);
                      setLocal(() {
                        testing = true;
                        result = null;
                      });
                      try {
                        await Dio().get(
                          host,
                          options: Options(
                            validateStatus: (_) => true,
                            sendTimeout: const Duration(seconds: 5),
                            receiveTimeout: const Duration(seconds: 5),
                          ),
                        );
                        ok = true;
                        result = 'Connected.';
                      } catch (_) {
                        ok = false;
                        result =
                            'Cannot reach the server. Check the address, that '
                            'the backend is running, and the same Wi-Fi.';
                      }
                      setLocal(() => testing = false);
                    },
              child: const Text('Test'),
            ),
            ElevatedButton(
              onPressed: () async {
                await AppConfig.save(controller.text);
                if (mounted) setState(() {});
                if (dialogContext.mounted) Navigator.pop(dialogContext);
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    _emailController.dispose();
    _emailFocus.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  /// Keeps the last 5 e-mails, newest first.
  Future<void> _rememberEmail(String email) async {
    final prefs = await SharedPreferences.getInstance();
    final old = prefs.getStringList(_emailsKey) ?? [];
    final emails = [email, ...old.where((e) => e != email)].take(5).toList();
    await prefs.setStringList(_emailsKey, emails);
  }

  Future<void> _login() async {
    if (!_formKey.currentState!.validate()) return;

    setState(() => _errorMessage = null);

    final authService = Provider.of<AuthService>(context, listen: false);
    final result = await authService.login(
      _emailController.text.trim(),
      _passwordController.text,
    );

    if (!mounted) return;

    if (result['success']) {
      TextInput.finishAutofillContext(); // the phone may offer to save it
      await _rememberEmail(_emailController.text.trim());
      if (!mounted) return;
      if (result['role'] == 'Admin') {
        Navigator.pushReplacement(
          context,
          MaterialPageRoute(builder: (_) => const AdminHomeScreen()),
        );
      } else {
        Navigator.pushReplacement(
          context,
          MaterialPageRoute(builder: (_) => const HomeScreen()),
        );
      }
    } else if (result['verification_required'] == true) {
      // Correct password, but the e-mail is not verified yet.
      final email =
          (result['email'] as String?) ?? _emailController.text.trim();
      final verified = await Navigator.push<bool>(
        context,
        MaterialPageRoute(
          builder: (_) => VerifyEmailScreen(email: email, sendCodeOnOpen: true),
        ),
      );
      if (!mounted) return;
      if (verified == true) {
        await _login(); // verified now: sign in with the typed password
      } else {
        setState(() => _errorMessage = 'Please verify your email to continue.');
      }
    } else {
      setState(() => _errorMessage = result['message']);
    }
  }

  @override
  Widget build(BuildContext context) {
    final authService = Provider.of<AuthService>(context);

    return Scaffold(
      backgroundColor: Colors.grey[50],
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_showServerSettings)
                Align(
                  alignment: Alignment.centerRight,
                  child: IconButton(
                    tooltip: 'Server address',
                    icon: const Icon(Icons.dns_outlined, color: Color(0xFF2E5090)),
                    onPressed: _showServerDialog,
                  ),
                )
              else
                const SizedBox(height: 48), // same space as the icon, so the layout does not move
              const SizedBox(height: 16),

              // Header
              Center(
                child: Column(
                  children: [
                    Container(
                      width: 80,
                      height: 80,
                      decoration: BoxDecoration(
                        color: const Color(0xFF1F3864),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: const Icon(
                        Icons.sign_language,
                        size: 45,
                        color: Colors.white,
                      ),
                    ),
                    const SizedBox(height: 20),
                    const Text(
                      'Welcome Back',
                      style: TextStyle(
                        fontSize: 28,
                        fontWeight: FontWeight.bold,
                        color: Color(0xFF1F3864),
                      ),
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      'Sign in to HamKalaam',
                      style: TextStyle(
                        fontSize: 15,
                        color: Colors.grey,
                      ),
                    ),
                    if (_showServerSettings) ...[
                      const SizedBox(height: 6),
                      Text(
                        'Server: ${AppConfig.apiHost}',
                        style: const TextStyle(fontSize: 11, color: Colors.grey),
                      ),
                    ],
                  ],
                ),
              ),

              const SizedBox(height: 40),

              // Error message
              if (_errorMessage != null)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  margin: const EdgeInsets.only(bottom: 16),
                  decoration: BoxDecoration(
                    color: Colors.red[50],
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: Colors.red[200]!),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.error_outline,
                          color: Colors.red[700], size: 18),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _errorMessage!,
                          style: TextStyle(
                              color: Colors.red[700], fontSize: 13),
                        ),
                      ),
                    ],
                  ),
                ),

              // Form
              AutofillGroup(
                // Offer to save the password only after a successful login.
                onDisposeAction: AutofillContextAction.cancel,
                child: Form(
                key: _formKey,
                child: Column(
                  children: [
                    // Email field
                    RawAutocomplete<String>(
                      textEditingController: _emailController,
                      focusNode: _emailFocus,
                      optionsBuilder: (value) {
                        final typed = value.text.trim().toLowerCase();
                        if (typed.isEmpty) return const Iterable<String>.empty();
                        return _savedEmails.where((e) =>
                            e.toLowerCase().startsWith(typed) &&
                            e.toLowerCase() != typed);
                      },
                      optionsViewBuilder: (context, onSelected, options) =>
                          Align(
                        alignment: Alignment.topLeft,
                        child: Material(
                          elevation: 4,
                          borderRadius: BorderRadius.circular(12),
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                                maxHeight: 200,
                                maxWidth:
                                    MediaQuery.of(context).size.width - 48),
                            child: ListView(
                              padding: EdgeInsets.zero,
                              shrinkWrap: true,
                              children: [
                                for (final email in options)
                                  ListTile(
                                    title: Text(email),
                                    onTap: () => onSelected(email),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      fieldViewBuilder:
                          (context, controller, focusNode, onSubmitted) =>
                              TextFormField(
                      controller: controller,
                      focusNode: focusNode,
                      autofillHints: const [
                        AutofillHints.username,
                        AutofillHints.email,
                      ],
                      keyboardType: TextInputType.emailAddress,
                      decoration: InputDecoration(
                        labelText: 'Email Address',
                        prefixIcon: const Icon(Icons.email_outlined),
                        filled: true,
                        fillColor: Colors.white,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide(color: Colors.grey[300]!),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide(color: Colors.grey[300]!),
                        ),
                      ),
                      validator: (value) {
                        if (value == null || value.isEmpty) {
                          return 'Please enter your email';
                        }
                        if (!RegExp(r'^[\w-\.]+@([\w-]+\.)+[\w-]{2,4}$')
                            .hasMatch(value)) {
                          return 'Please enter a valid email';
                        }
                        return null;
                      },
                    ),
                    ),

                    const SizedBox(height: 16),

                    // Password field
                    TextFormField(
                      controller: _passwordController,
                      obscureText: _obscurePassword,
                      autofillHints: const [AutofillHints.password],
                      decoration: InputDecoration(
                        labelText: 'Password',
                        prefixIcon: const Icon(Icons.lock_outline),
                        suffixIcon: IconButton(
                          icon: Icon(
                            _obscurePassword
                                ? Icons.visibility_outlined
                                : Icons.visibility_off_outlined,
                          ),
                          onPressed: () => setState(
                              () => _obscurePassword = !_obscurePassword),
                        ),
                        filled: true,
                        fillColor: Colors.white,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide(color: Colors.grey[300]!),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide(color: Colors.grey[300]!),
                        ),
                      ),
                      validator: (value) {
                        if (value == null || value.isEmpty) {
                          return 'Please enter your password';
                        }
                        if (value.length < 8) {
                          return 'Password must be at least 8 characters';
                        }
                        return null;
                      },
                    ),

                    const SizedBox(height: 8),

                    // Forgot password
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton(
                        onPressed: () {
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                                builder: (_) => const ForgotPasswordScreen()),
                          );
                        },
                        child: const Text(
                          'Forgot Password?',
                          style: TextStyle(color: Color(0xFF2E5090)),
                        ),
                      ),
                    ),

                    const SizedBox(height: 8),

                    // Login button
                    authService.isLoading
                        ? const CircularProgressIndicator()
                        : ElevatedButton(
                            onPressed: _login,
                            child: const Text(
                              'Sign In',
                              style: TextStyle(
                                  fontSize: 16, fontWeight: FontWeight.w600),
                            ),
                          ),

                    const SizedBox(height: 24),

                    // Register link
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Text(
                          "Don't have an account? ",
                          style: TextStyle(color: Colors.grey),
                        ),
                        GestureDetector(
                          onTap: () {
                            Navigator.push(
                              context,
                              MaterialPageRoute(
                                  builder: (_) => const RegisterScreen()),
                            );
                          },
                          child: const Text(
                            'Register',
                            style: TextStyle(
                              color: Color(0xFF1F3864),
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
