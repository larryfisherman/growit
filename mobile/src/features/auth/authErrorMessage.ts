// Explicit extension: this module is loaded both by Metro and by node --test.
import { MIN_PASSWORD_LENGTH } from './credentials.ts';

/// What the user was doing when it failed. The same Cognito error name means different
/// things in different places - NotAuthorizedException is a wrong password at sign-in but
/// a closed registration at sign-up - so the message depends on both.
export type AuthAction =
  | 'SignIn'
  | 'SignUp'
  | 'ConfirmSignUp'
  | 'ResendCode'
  | 'ForgotPassword'
  | 'ResetPassword';

/// Duck-typed rather than `instanceof CognitoRejection`, as in api/errors.ts, so this stays
/// a pure module with no import of the Cognito client and its env checks.
type ErrorLike = { name?: unknown; message?: unknown; httpStatus?: unknown };

const NO_CONNECTION = 'Brak połączenia. Sprawdź internet i spróbuj ponownie';
const TOO_MANY_TRIES = 'Za dużo prób. Spróbuj za kilka minut';
const ALREADY_CONFIRMED = 'Konto jest już potwierdzone. Zaloguj się';
const WRONG_CODE = 'Nieprawidłowy kod';
const EXPIRED_CODE = 'Kod wygasł. Wyślij nowy';
const PASSWORD_TOO_SHORT = `Hasło musi mieć co najmniej ${MIN_PASSWORD_LENGTH} znaków`;
const PASSWORD_EDGE_SPACES = 'Hasło nie może zaczynać się ani kończyć spacją';

/// Cognito's way of saying the account is confirmed already: ConfirmSignUp answers
/// NotAuthorized "Current status is CONFIRMED", ResendConfirmationCode answers
/// InvalidParameter "User is already confirmed". Both mean the code step is done - for
/// instance when the first confirm landed but its answer was lost to a timeout - so the
/// screens move on to signing in instead of showing an error.
export const isAlreadyConfirmed = (error: unknown): boolean => {
  const { name, message } = (error ?? {}) as ErrorLike;
  if (typeof message !== 'string') return false;
  return (
    (name === 'NotAuthorizedException' && /status is CONFIRMED/i.test(message)) ||
    (name === 'InvalidParameterException' && /already confirmed/i.test(message))
  );
};

/// The pool's e-mail allowance (COGNITO_DEFAULT: 50 a day) is spent. Unlike the per-user
/// "Attempt limit exceeded", waiting a few minutes does not help.
const isDailyEmailLimit = (name: string, message: string) =>
  name === 'LimitExceededException' && /daily/i.test(message);

const DAILY_LIMIT = 'Nie udało się wysłać kodu: wyczerpany dzienny limit maili. Spróbuj później, najpóźniej jutro';

/// Answers that depend on the action. `undefined` hands the error on to the common rules.
const byAction = (action: AuthAction, name: string, message: string): string | undefined => {
  switch (action) {
    case 'SignIn':
      if (name === 'NotAuthorizedException') {
        if (/attempts exceeded/i.test(message)) return 'Za dużo nieudanych prób. Spróbuj za kilka minut';
        if (/disabled/i.test(message)) return 'To konto jest zablokowane';
        // prevent_user_existence_errors answers an unknown address the same way.
        return 'Nieprawidłowy e-mail lub hasło';
      }
      if (name === 'UserNotConfirmedException') return 'Konto nie jest potwierdzone. Wpisz kod z e-maila';
      if (name === 'PasswordResetRequiredException') return 'Musisz ustawić nowe hasło';
      return undefined;

    case 'SignUp':
      if (name === 'UsernameExistsException') return 'Konto z tym mailem już istnieje. Zaloguj się';
      // The sign-up circuit breaker sets AllowAdminCreateUserOnly; Cognito then refuses
      // every SignUp this way.
      if (name === 'NotAuthorizedException') return 'Rejestracja chwilowo wyłączona';
      // The daily e-mail quota ran out: the account WAS created, only the code was not sent.
      if (name === 'LimitExceededException') {
        return 'Konto założone, ale nie udało się wysłać kodu. Spróbuj ponownie wysłać kod później';
      }
      if (name === 'InvalidParameterException') {
        if (/password/i.test(message)) return PASSWORD_EDGE_SPACES;
        if (/email/i.test(message)) return 'Nieprawidłowy adres e-mail';
      }
      return undefined;

    case 'ConfirmSignUp':
      if (name === 'NotAuthorizedException' && /CONFIRMED/.test(message)) return ALREADY_CONFIRMED;
      return undefined;

    case 'ResendCode':
      if (name === 'InvalidParameterException' && /confirmed/i.test(message)) return ALREADY_CONFIRMED;
      if (isDailyEmailLimit(name, message)) return DAILY_LIMIT;
      return undefined;

    case 'ForgotPassword':
      if (isDailyEmailLimit(name, message)) return DAILY_LIMIT;
      // An account that never confirmed its address has nowhere to send the code.
      if (name === 'InvalidParameterException' && /verified|registered/i.test(message)) {
        return 'To konto nie jest potwierdzone, więc nie można zresetować hasła';
      }
      return undefined;

    case 'ResetPassword':
      if (name === 'InvalidParameterException' && /password/i.test(message)) return PASSWORD_EDGE_SPACES;
      return undefined;
  }
};

/// The same in every action.
const common: Record<string, string> = {
  CodeMismatchException: WRONG_CODE,
  ExpiredCodeException: EXPIRED_CODE,
  InvalidPasswordException: PASSWORD_TOO_SHORT,
  LimitExceededException: TOO_MANY_TRIES,
  TooManyRequestsException: TOO_MANY_TRIES,
  TooManyFailedAttemptsException: TOO_MANY_TRIES,
};

/// The line shown under an auth form, in Polish, for whatever a Cognito call threw.
///
/// cognito.ts keeps Cognito's own English text on the error, because the session logic
/// reads the error's name and nothing else. This is where it becomes something a user
/// can act on.
export const authErrorMessage = (action: AuthAction, error: unknown): string | null => {
  if (error === null || error === undefined) return null;

  const { name, message, httpStatus } = error as ErrorLike;
  const errorName = typeof name === 'string' ? name : '';
  const text = typeof message === 'string' ? message : '';

  // No answer at all. React Native's fetch rejects with a TypeError when there is no
  // network, the 12 s timeout aborts the call, and a body that is not JSON (a captive
  // portal's login page) fails to parse.
  if (errorName === 'AbortError') return 'Serwer nie odpowiedział. Spróbuj ponownie';
  if (error instanceof TypeError || error instanceof SyntaxError) return NO_CONNECTION;

  // Only a CognitoRejection carries an HTTP status. Anything else is our own error,
  // already written in Polish.
  if (typeof httpStatus !== 'number') return text || 'Coś poszło nie tak. Spróbuj ponownie';

  if (httpStatus >= 500) return 'Logowanie chwilowo nie działa. Spróbuj za chwilę';

  return (
    byAction(action, errorName, text) ??
    common[errorName] ??
    `Coś poszło nie tak (${errorName || httpStatus}). Spróbuj ponownie`
  );
};
