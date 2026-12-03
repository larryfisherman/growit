import { useMutation } from '@tanstack/react-query';
import { authMutationOptions } from '../../../auth/authMutationOptions';
import { confirmSignUp } from '../../../auth/cognito';
import { isAlreadyConfirmed } from '../authErrorMessage';

type Args = { email: string; code: string };

export const useConfirmSignUp = () =>
  useMutation({
    // Confirming is idempotent for the user: if Cognito says the account is confirmed
    // already (an earlier attempt landed but its answer timed out), that is a success,
    // and the screen goes on to sign in rather than repeating a refused confirm.
    mutationFn: ({ email, code }: Args) =>
      confirmSignUp(email, code).catch((error: unknown) => {
        if (isAlreadyConfirmed(error)) return;
        throw error;
      }),
    ...authMutationOptions,
  });
