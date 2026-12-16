import '../../models/external/user.dart';
import '../session/session_manager.dart';

/// Public fallback only. It is never treated as a server identity echo.
User publicResponseUser(User? serverUser) =>
    serverUser ?? SessionManager.instance.getCachedUser() ?? const User();
