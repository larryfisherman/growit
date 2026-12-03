import { useState } from 'react';
import { View, Text } from 'react-native';
import { NativeStackScreenProps } from '@react-navigation/native-stack';
import { Button } from '../../../theme/components/Button';
import { AuthStackParamList } from '../../../navigation/types';
import { useConfirmSignUp } from '../hooks/useConfirmSignUp';
import { useResendConfirmationCode } from '../hooks/useResendConfirmationCode';
import { useSignIn } from '../hooks/useSignIn';
import { AuthScreenLayout } from '../components/AuthScreenLayout';
import { AuthError } from '../components/AuthError';
import { authErrorMessage, isAlreadyConfirmed } from '../authErrorMessage';
import { CodeSentNotice } from '../components/CodeSentNotice';
import { ResendCodeLink } from '../components/ResendCodeLink';
import { VerificationCodeInput } from '../components/VerificationCodeInput';
import { VERIFICATION_CODE_LENGTH } from '../credentials';

type Props = NativeStackScreenProps<AuthStackParamList, 'ConfirmSignUp'>;

export const ConfirmSignUpScreen = ({ route, navigation }: Props) => {
  const { email, password, reason } = route.params;
  const [code, setCode] = useState('');

  const confirm = useConfirmSignUp();
  const resend = useResendConfirmationCode();
  const signIn = useSignIn();

  const error = confirm.error
    ? authErrorMessage('ConfirmSignUp', confirm.error)
    : signIn.error
      ? authErrorMessage('SignIn', signIn.error)
      : authErrorMessage('ResendCode', resend.error);
  const isConfirming = confirm.isPending || signIn.isPending;

  const signInOrGoToLogin = () =>
    password ? signIn.mutate({ email, password }) : navigation.replace('Login');

  // A code works once. If the account is already confirmed and only the sign-in after it
  // failed (a timeout on a slow link), trying again must sign in, not confirm a second
  // time - Cognito would refuse that and the screen would claim the code was wrong.
  const handleConfirm = () =>
    confirm.isSuccess
      ? signInOrGoToLogin()
      : confirm.mutate({ email, code }, { onSuccess: signInOrGoToLogin });

  const handleResend = () => {
    // Resetting a confirm still in flight would detach it: its success would never
    // reach this screen and the sign-in after it would not run. The link is hidden
    // meanwhile; this is the second guard.
    if (isConfirming) return;
    // The error on screen belongs to the old code; leaving it there would hide the
    // "new code sent" notice and invite another tap, which spends another e-mail.
    confirm.reset();
    signIn.reset();
    resend.mutate(email, {
      // Nothing left to confirm - go straight to signing in.
      onError: (error) => {
        if (isAlreadyConfirmed(error)) signInOrGoToLogin();
      },
    });
  };

  const lead =
    reason === 'codeNotSent' ? (
      <>
        Konto <Text className="text-fg">{email}</Text> jest założone, ale nie udało się wysłać
        kodu. Poproś o nowy później.
      </>
    ) : reason === 'unconfirmed' ? (
      <>
        Konto <Text className="text-fg">{email}</Text> czeka na potwierdzenie. Wpisz kod z maila
        albo poproś o nowy - poprzedni mógł wygasnąć.
      </>
    ) : (
      <>
        Wysłaliśmy 6-cyfrowy kod na <Text className="text-fg">{email}</Text>. Wpisz go poniżej.
      </>
    );

  return (
    <AuthScreenLayout
      eyebrow="[ POTWIERDZENIE ]"
      title="Sprawdź"
      accent="skrzynkę."
      lead={lead}
    >
      <View className="mt-10">
        <VerificationCodeInput value={code} onChange={setCode} />
      </View>

      <AuthError message={error} />

      {resend.isSuccess && !error && <CodeSentNotice />}

      <View className="mt-auto pt-10">
        <Button
          label={isConfirming ? 'Potwierdzam...' : 'Potwierdź →'}
          variant="primary"
          onPress={handleConfirm}
          disabled={code.length !== VERIFICATION_CODE_LENGTH || isConfirming}
        />
      </View>

      {/* Once confirmed, a new code is useless and Cognito refuses to send one. */}
      {/* Nor while a confirm or the sign-in after it is in flight (see handleResend). */}
      {!confirm.isSuccess && !isConfirming && (
        <ResendCodeLink isPending={resend.isPending} onPress={handleResend} />
      )}
    </AuthScreenLayout>
  );
};
