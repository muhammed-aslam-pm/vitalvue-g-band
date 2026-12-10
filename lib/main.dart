import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:google_fonts/google_fonts.dart';

import 'auth/auth_interceptor.dart';
import 'auth/auth_repository.dart';
import 'auth/auth_token_store.dart';
import 'bloc/auth_bloc.dart';
import 'bloc/auth_event.dart';
import 'bloc/auth_state.dart';
import 'bloc/patients_bloc.dart';
import 'bloc/patients_event.dart';
import 'cloud/patients_repository.dart';
import 'cloud/vitals_sse_service.dart';
import 'ui/pages/login_page.dart';
import 'ui/pages/staff_dashboard_page.dart';
import 'background/background_service.dart';

// ── Configuration — edit these or pass via --dart-define ─────────────────────
const _kDefaultSentryDsn =
    'https://dd4d1111c317b961e3f1f6e80430ea9a@o4512067849945088.ingest.us.sentry.io/4512067856105472';
const _kApiBaseUrl = String.fromEnvironment(
  'BAND_API_URL',
  defaultValue: 'https://vitalvue-api.genesysailabs.com',
);

// ─────────────────────────────────────────────────────────────────────────────

void main() async {
  SentryWidgetsFlutterBinding.ensureInitialized();
  await initializeBackgroundService();
  SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    statusBarIconBrightness: Brightness.dark,
  ));

  await SentryFlutter.init(
    (options) {
      options.dsn = const String.fromEnvironment('SENTRY_DSN', defaultValue: _kDefaultSentryDsn);
      options.tracesSampleRate = 1.0; // 100% sample rate during development & initial setup
      options.sendDefaultPii = true;
    },
    appRunner: () async {
      runApp(
        SentryScreenshotWidget(
          child: SentryUserInteractionWidget(
            child: const GBandMonitorApp(),
          ),
        ),
      );
    },
  );
}

class GBandMonitorApp extends StatefulWidget {
  const GBandMonitorApp({super.key});

  @override
  State<GBandMonitorApp> createState() => _GBandMonitorAppState();
}

class _GBandMonitorAppState extends State<GBandMonitorApp> {
  // ── Singletons created once ───────────────────────────────────────────────
  late final AuthTokenStore _tokenStore;
  late final AuthRepository _authRepo;
  late final AuthBloc _authBloc;
  late final AuthInterceptor _authInterceptor;
  late final VitalsSseService _sseService;
  late final PatientsRepository _patientsRepo;
  late final PatientsBloc _patientsBloc;

  @override
  void initState() {
    super.initState();
    _tokenStore = AuthTokenStore();
    _authRepo = AuthRepository(baseUrl: _kApiBaseUrl, store: _tokenStore);

    _authBloc = AuthBloc(repository: _authRepo, store: _tokenStore);

    _authInterceptor = AuthInterceptor(
      store: _tokenStore,
      repository: _authRepo,
      // When the refresh token is also expired, force the user back to login.
      onLogout: () => _authBloc.forceLogout(),
    );

    _patientsRepo = PatientsRepository(
      baseUrl: _kApiBaseUrl,
      authInterceptor: _authInterceptor,
    );
    _sseService = VitalsSseService(
      baseUrl: _kApiBaseUrl,
      tokenStore: _tokenStore,
    );
    _patientsBloc = PatientsBloc(
      repository: _patientsRepo,
      sseService: _sseService,
    );

    // Check for persisted token on startup.
    _authBloc.add(const AuthCheckStatus());
  }

  @override
  void dispose() {
    _authBloc.close();
    _patientsBloc.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MultiRepositoryProvider(
      providers: [
        RepositoryProvider.value(value: _patientsRepo),
      ],
      child: MultiBlocProvider(
        providers: [
          BlocProvider.value(value: _authBloc),
          BlocProvider.value(value: _patientsBloc),
        ],
        child: MaterialApp(
          title: 'VitalVue Staff',
          debugShowCheckedModeBanner: false,
          theme: _buildTheme(),
          home: BlocConsumer<AuthBloc, AuthState>(
            listener: (context, state) {
              if (state is AuthUnauthenticated) {
                context.read<PatientsBloc>().add(const StopPatients());
              }
            },
            builder: (context, state) {
              if (state is AuthAuthenticated) {
                return const StaffDashboardPage();
              }
              return switch (state) {
                AuthInitial() => const _SplashScreen(),
                _ => const LoginPage(),
              };
            },
          ),
        ),
      ),
    );
  }

  ThemeData _buildTheme() {
    return ThemeData(
      brightness: Brightness.light,
      scaffoldBackgroundColor: const Color(0xFFF5F7FA),
      colorScheme: const ColorScheme.light(
        primary: Color(0xFF1A73E8),
        secondary: Color(0xFF00BFA5),
        surface: Colors.white,
        error: Color(0xFFE53935),
      ),
      textTheme: GoogleFonts.interTextTheme(ThemeData.light().textTheme),
      useMaterial3: true,
    );
  }
}

// ── Splash shown for the <100 ms token-check ─────────────────────────────────
class _SplashScreen extends StatelessWidget {
  const _SplashScreen();

  @override
  Widget build(BuildContext context) {
    return const Scaffold(
      backgroundColor: Color(0xFFF5F7FA),
      body: Center(
        child: CircularProgressIndicator(
          color: Color(0xFF1A73E8),
          strokeWidth: 2,
        ),
      ),
    );
  }
}
