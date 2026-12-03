/// The plan-editing screens, mounted in both the Today and Plans stacks so editing a plan
/// never switches tabs.
type PlanEditingParamList = {
  PlanDetail: { planId: string | null };
  PlanDay: { dayId: string };
  PlanDayExercisePicker: { dayId: string };
};

/// The workout-session screens, mounted in both the Today and Calendar stacks so a session
/// opened from either tab can be viewed and extended in place.
export type WorkoutSessionParamList = {
  WorkoutDetail: { workoutId: string };
  AddExerciseToWorkout: { workoutId: string };
};

export type AuthStackParamList = {
  Welcome: undefined;
  Login: undefined;
  Register: undefined;
  /// `reason` changes what the screen says: the code could not be sent at sign-up
  /// (daily e-mail quota), or the user arrived from the login form with an account that
  /// was never confirmed and whose code may have expired.
  ConfirmSignUp: { email: string; password?: string; reason?: 'codeNotSent' | 'unconfirmed' };
  ForgotPassword: { email?: string };
  ResetPassword: { email: string };
};

export type TodayStackParamList = {
  TodayWorkout: undefined;
  StartFromPlanDay: undefined;
} & WorkoutSessionParamList &
  PlanEditingParamList;

export type CalendarStackParamList = {
  CalendarHome: undefined;
} & WorkoutSessionParamList;

export type PlansStackParamList = {
  PlansList: undefined;
} & PlanEditingParamList;

export type RootStackParamList = {
  Main: undefined;
  Settings: undefined;
  Auth: undefined;
};
