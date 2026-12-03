/// <reference types="node" />
import assert from 'node:assert/strict';
import { describe, test } from 'node:test';
import { CognitoRejection } from '../../auth/cognito.ts';
import { authErrorMessage, isAlreadyConfirmed, type AuthAction } from './authErrorMessage.ts';

const rejected = (name: string, message = '', httpStatus = 400) =>
  new CognitoRejection(message, name, httpStatus);

/// Every row is something Cognito really answers for this pool (email username, LITE tier,
/// prevent_user_existence_errors on, password policy of 6 characters and nothing else).
const cases: [AuthAction, Error, string][] = [
  ['SignIn', rejected('NotAuthorizedException', 'Incorrect username or password.'), 'Nieprawidłowy e-mail lub hasło'],
  ['SignIn', rejected('NotAuthorizedException', 'Password attempts exceeded'), 'Za dużo nieudanych prób. Spróbuj za kilka minut'],
  ['SignIn', rejected('NotAuthorizedException', 'User is disabled.'), 'To konto jest zablokowane'],
  ['SignIn', rejected('UserNotConfirmedException', 'User is not confirmed.'), 'Konto nie jest potwierdzone. Wpisz kod z e-maila'],
  ['SignIn', rejected('PasswordResetRequiredException'), 'Musisz ustawić nowe hasło'],

  ['SignUp', rejected('UsernameExistsException'), 'Konto z tym mailem już istnieje. Zaloguj się'],
  ['SignUp', rejected('NotAuthorizedException', 'SignUp is not permitted for this user pool'), 'Rejestracja chwilowo wyłączona'],
  ['SignUp', rejected('LimitExceededException', 'Exceeded daily email limit'), 'Konto założone, ale nie udało się wysłać kodu. Spróbuj ponownie wysłać kod później'],
  ['SignUp', rejected('InvalidPasswordException'), 'Hasło musi mieć co najmniej 6 znaków'],
  ['SignUp', rejected('InvalidParameterException', 'Invalid email address format.'), 'Nieprawidłowy adres e-mail'],
  ['SignUp', rejected('InvalidParameterException', "Value at 'password' failed to satisfy constraint"), 'Hasło nie może zaczynać się ani kończyć spacją'],

  ['ConfirmSignUp', rejected('CodeMismatchException'), 'Nieprawidłowy kod'],
  ['ConfirmSignUp', rejected('ExpiredCodeException'), 'Kod wygasł. Wyślij nowy'],
  ['ConfirmSignUp', rejected('NotAuthorizedException', 'User cannot be confirmed. Current status is CONFIRMED'), 'Konto jest już potwierdzone. Zaloguj się'],
  ['ConfirmSignUp', rejected('TooManyFailedAttemptsException'), 'Za dużo prób. Spróbuj za kilka minut'],

  ['ResendCode', rejected('InvalidParameterException', 'User is already confirmed.'), 'Konto jest już potwierdzone. Zaloguj się'],
  ['ResendCode', rejected('LimitExceededException', 'Attempt limit exceeded, please try after some time.'), 'Za dużo prób. Spróbuj za kilka minut'],
  ['ResendCode', rejected('LimitExceededException', 'Exceeded daily email limit for the operation or the account.'), 'Nie udało się wysłać kodu: wyczerpany dzienny limit maili. Spróbuj później, najpóźniej jutro'],
  ['ForgotPassword', rejected('LimitExceededException', 'Exceeded daily email limit for the operation or the account.'), 'Nie udało się wysłać kodu: wyczerpany dzienny limit maili. Spróbuj później, najpóźniej jutro'],

  ['ForgotPassword', rejected('InvalidParameterException', 'Cannot reset password for the user as there is no registered/verified email'), 'To konto nie jest potwierdzone, więc nie można zresetować hasła'],
  ['ForgotPassword', rejected('LimitExceededException'), 'Za dużo prób. Spróbuj za kilka minut'],

  ['ResetPassword', rejected('CodeMismatchException'), 'Nieprawidłowy kod'],
  ['ResetPassword', rejected('ExpiredCodeException'), 'Kod wygasł. Wyślij nowy'],
  ['ResetPassword', rejected('InvalidPasswordException'), 'Hasło musi mieć co najmniej 6 znaków'],

  ['SignIn', rejected('TooManyRequestsException', 'Rate exceeded'), 'Za dużo prób. Spróbuj za kilka minut'],
  ['SignIn', rejected('InternalErrorException', 'Internal error', 500), 'Logowanie chwilowo nie działa. Spróbuj za chwilę'],
];

describe('authErrorMessage', () => {
  for (const [action, error, expected] of cases) {
    test(`${action}: ${error.name} "${error.message}"`, () => {
      assert.equal(authErrorMessage(action, error), expected);
    });
  }

  test('an account confirmed already is recognised from either call', () => {
    assert.equal(isAlreadyConfirmed(rejected('NotAuthorizedException', 'User cannot be confirmed. Current status is CONFIRMED')), true);
    assert.equal(isAlreadyConfirmed(rejected('InvalidParameterException', 'User is already confirmed.')), true);
    assert.equal(isAlreadyConfirmed(rejected('NotAuthorizedException', 'Incorrect username or password.')), false);
    assert.equal(isAlreadyConfirmed(rejected('CodeMismatchException', 'Invalid verification code provided, please try again.')), false);
    assert.equal(isAlreadyConfirmed(null), false);
  });

  test('no error, no message', () => {
    assert.equal(authErrorMessage('SignIn', null), null);
    assert.equal(authErrorMessage('SignIn', undefined), null);
  });

  test('a request that never got an answer reads as a connection problem, whatever the action', () => {
    // React Native's fetch rejects with these when there is no network or it gives up.
    const noNetwork = new TypeError('Network request failed');
    const timedOut = Object.assign(new Error('Aborted'), { name: 'AbortError' });
    // A captive portal or proxy answering with HTML instead of JSON.
    const notJson = new SyntaxError("JSON Parse error: Unrecognized token '<'");

    assert.equal(authErrorMessage('SignUp', noNetwork), 'Brak połączenia. Sprawdź internet i spróbuj ponownie');
    assert.equal(authErrorMessage('SignIn', notJson), 'Brak połączenia. Sprawdź internet i spróbuj ponownie');
    assert.equal(authErrorMessage('ConfirmSignUp', timedOut), 'Serwer nie odpowiedział. Spróbuj ponownie');
  });

  test('an answer nobody planned for still names what came back, so a bug report has something to go on', () => {
    assert.equal(
      authErrorMessage('SignIn', rejected('ResourceNotFoundException', 'User pool client does not exist.')),
      'Coś poszło nie tak (ResourceNotFoundException). Spróbuj ponownie',
    );
  });

  test('our own errors are already in Polish and pass through as they are', () => {
    assert.equal(
      authErrorMessage('SignIn', new Error('Cognito nie zwróciło kompletu tokenów')),
      'Cognito nie zwróciło kompletu tokenów',
    );
  });
});
