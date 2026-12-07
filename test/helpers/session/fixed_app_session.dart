import 'package:quill_diary/application/session/app_session_controller.dart';
import 'package:quill_diary/application/session/session_state.dart';
import 'package:quill_diary/domain/security/unlocked_vault_session.dart';

class FixedAppSession extends AppSessionController {
  FixedAppSession(this.initial);

  FixedAppSession.locked()
    : this(const AppSessionState(status: AppLockStatus.locked));

  FixedAppSession.unlocked(UnlockedVaultSession session)
    : this(AppSessionState(status: AppLockStatus.unlocked, session: session));

  final AppSessionState initial;

  @override
  AppSessionState build() => initial;
}
