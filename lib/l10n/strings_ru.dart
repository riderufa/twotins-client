import 'strings.dart';

class StringsRu extends S {
  const StringsRu();

  @override
  String get appName => 'TwoTins';
  @override
  String get tagline =>
      'Сообщения шифруются на телефоне. Сервер не может их прочитать.';
  @override
  String get retry => 'Повторить';
  @override
  String get cancel => 'Отмена';
  @override
  String get signOut => 'Выйти';
  @override
  String get startupStorageErrorTitle =>
      'Не удалось открыть защищённое хранилище';
  @override
  String get startupStorageErrorBody =>
      'Не удалось открыть защищённое хранилище. Разблокируйте телефон и '
      'попробуйте ещё раз.';
  @override
  String get startupResetDataAction => 'Сбросить данные на этом устройстве';
  @override
  String get startupResetDataTitle => 'Сбросить данные на этом устройстве?';
  @override
  String get startupResetDataBody =>
      'Все сообщения и ключи шифрования на этом телефоне будут удалены. '
      'Понадобится войти заново, а собеседники увидят смену ключа безопасности.';
  @override
  String get startupResetDataConfirm => 'Сбросить данные';

  @override
  String get signInWithPasskey => 'Войти с ключом доступа';
  @override
  String get signInTryAgain => 'Попробовать снова';
  @override
  String get signInHelpTitle => 'Не находится ключ доступа?';
  @override
  String get signInHelpWhereApple =>
      'Ключ доступа хранится в связке ключей iCloud. Войдите на этом '
      'устройстве в тот же Apple ID и проверьте, что связка ключей iCloud '
      'включена в настройках Apple ID.';
  @override
  String get signInHelpWhereGoogle =>
      'Ключ доступа хранится в менеджере паролей (например, Google). Войдите '
      'на этом телефоне в тот же аккаунт Google или менеджер паролей.';
  @override
  String get signInHelpWhereOther =>
      'Ключ доступа хранится в менеджере паролей — например в связке ключей '
      'iCloud или в менеджере паролей Google. Войдите на этом устройстве в '
      'тот же Apple ID (с включённой связкой ключей iCloud), аккаунт Google '
      'или менеджер паролей.';
  @override
  String get signInHelpOtherDevice =>
      'Можно войти ключом с другого устройства: системное окно покажет '
      'QR-код.';
  @override
  String get signInHelpLost =>
      'Если ключ потерян, аккаунт восстановить нельзя. Можно создать новый.';
  @override
  String get createAccount => 'Создать аккаунт';
  @override
  String get sessionEnded => 'Сеанс завершён. Войдите снова.';

  @override
  String get signupTitle => 'Регистрация';
  @override
  String get emailTitle => 'Ваша почта';
  @override
  String get emailInUseTitle => 'На этот адрес уже есть аккаунт';
  @override
  String get emailInUseBody =>
      'Войти в него можно только его ключом доступа. Создать новый аккаунт? '
      'Контакты, группы и переписка старого не перейдут. Старый аккаунт '
      'останется у того, у кого есть его ключ доступа, но без этого адреса.';
  @override
  String get emailInUseCreateNew => 'Создать новый аккаунт';
  @override
  String get emailExplainer =>
      'Отправим на неё код из 6 цифр. Восстановить аккаунт по почте нельзя: '
      'вход только по ключу доступа на телефоне.';
  @override
  String get emailLabel => 'Email';
  @override
  String get getCode => 'Получить код';
  @override
  String get codeTitle => 'Код из письма';
  @override
  String codeSentTo(String email) =>
      'Отправили на $email. Код действует 10 минут.';
  @override
  String get continueLabel => 'Продолжить';
  @override
  String resendIn(int seconds) => 'Отправить снова через $seconds с';
  @override
  String get resendCode => 'Отправить код снова';
  @override
  String get nameTitle => 'Как вас зовут';
  @override
  String get nameExplainer =>
      'Это имя увидят ваши контакты. Потом его можно изменить.';
  @override
  String get nameLabel => 'Имя';
  @override
  String get passkeyExplainer =>
      'Дальше телефон предложит создать ключ доступа (passkey). Он хранится '
      'в менеджере паролей и заменяет пароль.';
  @override
  String get createPasskey => 'Создать ключ доступа';

  @override
  String get deviceSetupProgress => 'Создаём ключи шифрования на этом телефоне…';
  @override
  String get deviceSetupFailed => 'Не удалось подключить телефон';
  @override
  String get conflictTitle => 'Аккаунт уже открыт на другом телефоне';
  @override
  String get conflictIntro =>
      'TwoTins работает только на одном телефоне. Если перенести аккаунт сюда:';
  @override
  String get conflictOldPhoneSignedOut => 'старый телефон выйдет из аккаунта;';
  @override
  String get conflictHistoryStays =>
      'переписка останется на старом телефоне и сюда не перенесётся;';
  @override
  String get conflictUndeliveredLost =>
      'сообщения, которые старый телефон ещё не получил, пропадут;';
  @override
  String get conflictKeyChanged =>
      'контакты увидят, что ваш ключ шифрования сменился.';
  @override
  String get conflictConfirm => 'Перенести аккаунт на этот телефон';
  @override
  String get conflictCancel => 'Не переносить';

  @override
  String get chatsTitle => 'Чаты';
  @override
  String get homePlaceholder => 'Телефон подключён. Чаты появятся здесь.';
  @override
  String get signOutQuestion => 'Выйти из аккаунта?';
  @override
  String get signOutExplainer =>
      'Переписка и ключи шифрования останутся на этом телефоне. '
      'Чтобы вернуться, войдите с ключом доступа.';

  @override
  String get chatsEmpty =>
      'Чатов пока нет. Добавьте контакт по приглашению, чтобы начать переписку.';
  @override
  String get addContact => 'Добавить контакт';
  @override
  String get noMessagesYet => 'Сообщений пока нет. Напишите первым!';
  @override
  String get messageHint => 'Сообщение';
  @override
  String get send => 'Отправить';
  @override
  String get undecryptable => 'Не удалось расшифровать сообщение.';
  @override
  String get unsupportedMessage =>
      'Это сообщение не поддерживается вашей версией приложения.';
  @override
  String get statusPending => 'Отправляется';
  @override
  String get statusSent => 'Отправлено';
  @override
  String get statusRead => 'Прочитано';
  @override
  String get statusFailed => 'Не отправлено';
  @override
  String get statusBlocked => 'Ждёт вашего подтверждения';
  @override
  String get statusNoPqKeys =>
      'Не отправлено: приложение собеседника пока не поддерживает постквантовое шифрование. '
      'Повторим со следующим сообщением.';
  @override
  String get statusUnreachable =>
      'Не отправлено: телефон собеседника недоступен. '
      'Повторим автоматически.';
  @override
  String get sendAgain => 'Отправить снова';
  @override
  String deviceConflictBanner(String name) =>
      'Сервер сообщает для контакта $name устройство, которое на этом телефоне '
      'записано за другим человеком. Отправка сообщений приостановлена. '
      'Доверяйте ему, только если проверили это у собеседника лично.';
  @override
  String get trustDevice => 'Доверять устройству';
  @override
  String deviceUnverifiedBanner(String name) =>
      'Сервер сообщает ещё одно устройство контакта $name, а ни один ключ '
      '$name вы пока не проверили. Отправка сообщений приостановлена. '
      'Сверьте коды безопасности, прежде чем доверять ему.';
  @override
  String deviceSameKeyBanner(String name) =>
      'Сообщения от $name пришли с другого устройства под ключом, которому '
      'вы доверяете. Отправка сообщений приостановлена. Доверяйте этому '
      'устройству, только если $name подтвердил(а) вам, что добавил(а) его.';
  @override
  String verifiedKeyChangedBanner(String name) =>
      'Ключ контакта $name, который вы проверяли, изменился. Так бывает при '
      'новом телефоне, но и при подмене ключа. Отправка сообщений '
      'приостановлена. Сверьте коды безопасности с $name ещё раз, прежде чем '
      'подтверждать.';
  @override
  String keyRejectedBanner(String name) =>
      'Вы отклонили новый ключ контакта $name: сообщения не отправляются, '
      'пока ключ не совпадёт с проверенным или вы не сверите новый.';
  @override
  String get dontTrust => 'Не доверять';
  @override
  String get dontTrustTitle => 'Не доверять новому ключу?';
  @override
  String dontTrustBody(String name) =>
      'Вы продолжите доверять прежнему ключу контакта $name. Сообщения, '
      'пришедшие под новым ключом, останутся нерасшифрованными, а '
      'отправка $name будет приостановлена, пока сервер снова не сообщит '
      'прежний ключ или вы не сверите новый.';
  @override
  String deferredNotice(int n) {
    final word = _plural(n, 'сообщение', 'сообщения', 'сообщений');
    return '$n $word под новым ключом. Сверьте и подтвердите ключ, чтобы прочитать.';
  }

  static String _plural(int n, String one, String few, String many) {
    final m10 = n % 10, m100 = n % 100;
    if (m10 == 1 && m100 != 11) return one;
    if (m10 >= 2 && m10 <= 4 && (m100 < 12 || m100 > 14)) return few;
    return many;
  }

  @override
  String get contactInfo => 'Контакт';
  @override
  String get verified => 'Проверен';
  @override
  String get notVerified => 'Не проверен';
  @override
  String get safetyNumber => 'Код безопасности';
  @override
  String safetyNumberExplainer(String name) =>
      'Сверьте эти цифры с $name при встрече или по звонку, которому вы '
      'доверяете, или отсканируйте код с экрана $name. Они совпадают на обоих '
      'телефонах, только если ваши ключи никто не подменил. Код меняется, когда '
      '$name переходит на новый телефон.';
  @override
  String get safetyNumberPending =>
      'Это код нового ключа, который ждёт вашего решения, а не ключа, '
      'которому вы доверяли до сих пор.';
  @override
  String get safetyNumberRejected => 'Это код ключа, который вы отклонили.';
  @override
  String get scanTheirCode => 'Сканировать код собеседника';
  @override
  String get markVerified => 'Отметить как проверенный';
  @override
  String get markVerifiedTitle => 'Отметить как проверенный?';
  @override
  String markVerifiedBody(String name) =>
      'Отмечайте, только если сверили все 60 цифр с $name при встрече или по '
      'звонку, которому доверяете, и они совпали.';
  @override
  String get safetyNumberMatch => 'Коды совпали. Ключ проверен.';
  @override
  String get safetyNumberMismatch =>
      'Коды не совпадают. Возможно, ключ подменили, или это код другого '
      'человека либо устаревший код. Ничего не изменено.';
  @override
  String get safetyNumberBadCode =>
      'Это не код безопасности этой версии приложения. Ничего не изменено.';
  @override
  String get safetyNumberChanged =>
      'Ключ контакта изменился, пока экран был открыт. Ничего не подтверждено: '
      'проверьте новый код.';
  @override
  String get noSafetyNumber => 'Ключ этого контакта пока неизвестен.';
  @override
  String get checkSafetyNumber => 'Сверить коды';
  @override
  String get keyChangedAgain =>
      'Ключ безопасности или устройство снова изменились. Проверьте и подтвердите ещё раз.';
  @override
  String get trustDeviceTitle => 'Доверять этому устройству?';
  @override
  String trustDeviceBody(String name) =>
      'Это устройство записано на телефоне за другим человеком. Если доверять '
      'ему, оно перейдёт к контакту $name, и сообщения с него будут показаны '
      'как сообщения $name. Делайте это, только если $name подтвердил(а) вам '
      'новое устройство.';
  @override
  String trustNewDeviceBody(String name) =>
      'Если доверять этому устройству, сообщения для $name пойдут на него, а '
      'сообщения с него будут показаны как сообщения $name. Делайте это, '
      'только если $name подтвердил(а) вам новое устройство.';
  @override
  String get deviceKeyMismatchNotice =>
      'Пришло сообщение с устройства этого контакта с неожиданным ключом '
      'безопасности. Показать его нельзя.';
  @override
  String keyChangedBanner(String name) =>
      'У контакта $name сменился ключ безопасности, скорее всего из-за нового '
      'телефона. Отправка сообщений приостановлена до вашего подтверждения.';
  @override
  String get confirmNewKey => 'Подтвердить новый ключ';
  @override
  String get you => 'Вы';

  @override
  String get aboutTitle =>
      'О приложении';
  @override
  String aboutVersion(String version) =>
      'Версия $version';
  @override
  String get aboutLicenseNotice =>
      'Это свободная программа: её можно использовать, изучать, изменять и распространять '
      'на условиях GNU Affero General Public License версии 3. Гарантий нет.';
  @override
  String get aboutSourceCode =>
      'Исходный код этой версии';
  @override
  String get aboutSourceRepository =>
      'Исходный код';
  @override
  String get aboutLinkCopied =>
      'Ссылка скопирована';
  @override
  String get aboutLicense =>
      'Лицензия';
  @override
  String get aboutThirdParty =>
      'Лицензии сторонних компонентов';
  @override
  String get privacyPolicy => 'Политика конфиденциальности';
  @override
  String get support => 'Поддержка';
  @override
  String get webLocalePrefix => '/ru';
  @override
  String get settingsTitle => 'Настройки';
  @override
  String get readReceiptsTitle => 'Отметки о прочтении';
  @override
  String get readReceiptsExplainer =>
      'Если отключить, вы не будете отправлять свои отметки и видеть чужие.';
  @override
  String get notificationsDisabledTitle => 'Уведомления выключены';
  @override
  String get notificationsDisabledExplainer =>
      'Включите уведомления в настройках системы, чтобы получать оповещения о новых сообщениях.';

  @override
  String get yourInvite => 'Ваше приглашение';
  @override
  String get inviteExplainer =>
      'Покажите QR-код или отправьте ссылку. Приглашение работает один раз '
      'и 24 часа. Ваша почта собеседнику не видна.';
  @override
  String get createInvite => 'Создать приглашение';
  @override
  String get shareInvite => 'Поделиться';
  @override
  String shareInviteText(String code) =>
      'Добавь меня в TwoTins. Открой приложение, нажми «Добавить контакт» '
      'и вставь: $code';
  @override
  String get haveInvite => 'Есть приглашение?';
  @override
  String get scanQr => 'Сканировать QR-код';
  @override
  String get pasteInvite => 'Код или сообщение с приглашением';
  @override
  String get add => 'Добавить';
  @override
  String get errInviteInvalid => 'Это не похоже на приглашение.';
  @override
  String get errInviteNotFound => 'Приглашение не найдено. Попросите новое.';
  @override
  String get errInviteUsed => 'Приглашение уже использовано. Попросите новое.';
  @override
  String get errInviteExpired => 'Срок приглашения истёк. Попросите новое.';
  @override
  String get errInviteSelf => 'Это ваше собственное приглашение.';
  @override
  String get errCamera =>
      'Нет доступа к камере. Разрешите его в настройках или вставьте код.';

  @override
  String get errPasskeyNoCredentials =>
      'На этом телефоне нет ключа доступа для TwoTins.';
  @override
  String get errPasskeyDomain =>
      'Приложение не связано с доменом сервера. Это ошибка настройки, '
      'сообщите администратору пилота.';
  @override
  String get errPasskeyUnsupported =>
      'Телефон не поддерживает ключи доступа. Нужны Android 9+ или iOS 16+ '
      'и включённая блокировка экрана.';
  @override
  String get errPasskeyNoProvider =>
      'Негде сохранить ключ доступа. Войдите в аккаунт Google '
      'или включите менеджер паролей.';
  @override
  String get errTimeout => 'Время ожидания истекло. Попробуйте ещё раз.';
  @override
  String get errPasskeyOther => 'Не удалось выполнить проверку ключом доступа.';
  @override
  String get errNetwork =>
      'Нет связи с сервером. Проверьте интернет и попробуйте ещё раз.';
  @override
  String get errCheckInput => 'Проверьте введённые данные.';
  @override
  String errRateLimited(Duration? retryAfter) {
    if (retryAfter == null) return 'Слишком много попыток. Подождите немного.';
    final m = (retryAfter.inSeconds / 60).ceil();
    return m <= 1
        ? 'Слишком много попыток. Повторите через минуту.'
        : 'Слишком много попыток. Повторите через $m ${_minutes(m)}.';
  }

  @override
  String get errEmailUnavailable =>
      'Не получилось отправить письмо. Попробуйте позже.';
  @override
  String errCodeInvalid(int? attemptsLeft) => attemptsLeft == null
      ? 'Неверный код.'
      : 'Неверный код. Осталось попыток: $attemptsLeft.';
  @override
  String get errCodeExpired => 'Код устарел. Запросите новый.';
  @override
  String get errCodeAttemptsExceeded =>
      'Слишком много неверных кодов. Запросите новый.';
  @override
  String get errCodeNoLongerValid =>
      'Этот код уже недействителен. Запросите новый.';
  @override
  String get errAccountExists =>
      'Этот адрес только что занял другой новый аккаунт. Подтвердите почту '
      'ещё раз.';
  @override
  String get errRegistrationExpired =>
      'Подтверждение почты устарело. Начните регистрацию заново.';
  @override
  String get errCeremonyInvalid => 'Проверка устарела. Попробуйте ещё раз.';
  @override
  String get errPasskeyInvalid => 'Сервер не принял ключ доступа.';
  @override
  String errServer(String code) =>
      'Ошибка сервера ($code). Попробуйте ещё раз.';
  @override
  String get errUnsupportedDbVersion =>
      'Ваша переписка сохранена более новой версией TwoTins. Обновите '
      'приложение, чтобы открыть её — все сообщения на месте.';
  @override
  String get errDbMigrationFailed =>
      'Не удалось обновить локальную базу данных. Перезапустите приложение; '
      'если не помогло, напишите в поддержку. Не удаляйте приложение, иначе '
      'переписка пропадёт.';
  @override
  String get errUnknown => 'Что-то пошло не так. Попробуйте ещё раз.';

  @override
  String get updateRequiredTitle => 'Обновите приложение';
  @override
  String get updateRequiredBody =>
      'Эта версия приложения больше не поддерживается. '
      'Установите последнюю версию, чтобы продолжить общение.';

  @override
  String get newGroup => 'Новая группа';
  @override
  String get groupInvitesTitle => 'Приглашения в группы';
  @override
  String get noGroupInvites => 'Нет приглашений в группы.';
  @override
  String get groupNameLabel => 'Название группы';
  @override
  String get groupNameDefault => 'Группа';
  @override
  String get createGroupAction => 'Создать группу';
  @override
  String get selectContactsToInvite => 'Пригласить контакты';
  @override
  String get accept => 'Принять';
  @override
  String get decline => 'Отклонить';
  @override
  String invitedBy(String name) => 'Пригласил(а): $name';
  @override
  String get groupInfoTitle => 'О группе';
  @override
  String get groupMembersTitle => 'Участники';
  @override
  String get roleOwner => 'Владелец';
  @override
  String get roleMember => 'Участник';
  @override
  String get inviteMembers => 'Пригласить контакты';
  @override
  String get noContactsToInvite => 'Нет контактов для приглашения.';
  @override
  String get renameGroup => 'Переименовать группу';
  @override
  String get save => 'Сохранить';
  @override
  String get removeMember => 'Исключить из группы';
  @override
  String get transferOwnership => 'Передать владение';
  @override
  String get leaveGroup => 'Выйти из группы';
  @override
  String get closeGroup => 'Закрыть группу';
  @override
  String confirmRemoveMember(String name) => 'Исключить $name из группы?';
  @override
  String confirmTransferOwnership(String name) =>
      'Передать владение группой участнику $name?';
  @override
  String get confirmLeaveGroup => 'Выйти из этой группы?';
  @override
  String get confirmCloseGroup =>
      'Закрыть эту группу? Никто больше не сможет писать в неё.';
  @override
  String get groupJoinedNotice => 'Вы вступили в группу';
  @override
  String groupRenamedNotice(String name) => 'Группа переименована в «$name»';
  @override
  String get groupClosedNotice => 'Группа закрыта.';
  @override
  String get groupNotMemberNotice => 'Вы больше не участник этой группы.';
  @override
  String get unknownMember => 'Участник';
  @override
  String get memberDeviceProblem =>
      'Устройство не удалось проверить: участник не получает ваши сообщения '
      'в этой группе';
  @override
  String undeliveredTo(int count) => count == 1
      ? 'Не доставлено 1 участнику'
      : 'Не доставлено $count участникам';

  @override
  String get errStaleGroupVersion =>
      'Состав группы изменился. Обновляем — попробуйте ещё раз.';
  @override
  String get errAlreadyMember => 'Этот пользователь уже состоит в группе.';
  @override
  String get errGroupFull => 'В группе достигнут лимит участников.';
  @override
  String get errGroupClosed => 'Эта группа закрыта.';
  @override
  String get errInviteAlreadyResponded =>
      'На это приглашение уже ответили или оно отменено.';
  @override
  String get errOwnerMustTransfer =>
      'Сначала передайте владение другому участнику.';
  @override
  String get errGroupNotEmpty =>
      'Закрыть можно только пустую группу. Сначала исключите участников.';
  @override
  String get errTargetNotMember => 'Этот пользователь больше не в группе.';
  @override
  String get errGroupForbidden => 'У вас нет прав для этого действия.';
  @override
  String get errGroupNotFound => 'Группа не найдена.';
  @override
  String get errGroupInviteNotFound => 'Приглашение в группу не найдено.';

  @override
  String get attachFile => 'Прикрепить';
  @override
  String get attachPhoto => 'Фото из галереи';
  @override
  String get attachVideo => 'Видео из галереи';
  @override
  String get attachDocument => 'Файл';
  @override
  String get statusUploading => 'Загружается…';
  @override
  String get attachmentPhotoLabel => 'Фото';
  @override
  String get attachmentVideoLabel => 'Видео';
  @override
  String get attachmentFileLabel => 'Файл';
  @override
  String get downloadAttachment => 'Скачать';
  @override
  String get downloadingAttachment => 'Скачивается…';
  @override
  String get uploadingAttachment => 'Загружается…';

  @override
  String get waitingForNetwork => 'Ожидание сети…';
  @override
  String get attachmentExpired => 'Вложение больше недоступно';
  @override
  String get attachmentCorrupted => 'Файл повреждён';
  @override
  String get attachmentOpenIn => 'Открыть в…';
  @override
  String get attachmentShareExport => 'Сохранить / Поделиться';
  @override
  String get attachmentOpenFailed => 'Не удалось открыть файл';
  @override
  String get attachmentRetry => 'Повторить';
  @override
  String get deleteMessage => 'Удалить';
  @override
  String get errAttachmentTooLarge =>
      'Файл слишком большой. Максимум — 100 МиБ после шифрования.';
  @override
  String get errQuotaExceeded => 'Превышена квота хранилища вложений.';
  @override
  String get errDiskFull => 'Недостаточно места на устройстве.';
  @override
  String get errAttachmentNotReady =>
      'Загрузка вложения не завершена. Попробуйте ещё раз.';
  @override
  String get unstrippedMetadataTitle => 'Метаданные не будут удалены';
  @override
  String unstrippedMetadataBody(String name) =>
      'Этот формат изображения ($name) может сохранить геометку и метаданные '
      'камеры. Всё равно отправить?';
  @override
  String get sendAnyway => 'Отправить';

  @override
  String get deleteAccountTitle => 'Удалить аккаунт';
  @override
  String get deleteAccountAction => 'Удалить аккаунт';
  @override
  String get deleteAccountIntro => 'Если удалить аккаунт:';
  @override
  String get deleteAccountPermanent =>
      'Аккаунт, контакты и переписка на этом телефоне удаляются навсегда, '
      'восстановить их нельзя.';
  @override
  String get deleteAccountPeersKeepHistory =>
      'У собеседников уже полученные сообщения останутся.';
  @override
  String get deleteAccountGroupsTransfer =>
      'Группы перейдут другому участнику, а если его нет — закроются.';
  @override
  String get deleteAccountEmailFreed =>
      'Почту можно будет использовать для нового аккаунта.';
  @override
  String get deleteAccountPasskeyManual =>
      'Passkey останется в менеджере паролей — его можно удалить вручную.';
  @override
  String get deleteAccountConfirmTitle => 'Удалить аккаунт навсегда?';
  @override
  String get deleteAccountConfirmBody =>
      'Это действие нельзя отменить. Потребуется подтверждение через passkey.';
  @override
  String get deleteAccountConfirmAction => 'Удалить';
  @override
  String get deleteAccountProgress => 'Удаляем аккаунт…';
  @override
  String get accountDeletedTitle => 'Аккаунт удалён';
  @override
  String get accountDeletedPasskeyHint =>
      'Passkey остался в менеджере паролей — его можно удалить вручную.';
  @override
  String get accountDeletedLabel => 'Аккаунт удалён';
  @override
  String get errWrongAccountPasskey =>
      'Выбран passkey от другого аккаунта. Ничего не удалено.';
  @override
  String get errFreshAuthRequired =>
      'Подтверждение через passkey истекло. Попробуйте ещё раз.';
  @override
  String get errDeleteUnconfirmed =>
      'Не удалось подтвердить удаление аккаунта. Попробуйте ещё раз.';

  @override
  String get blockUser => 'Заблокировать';
  @override
  String get unblockUser => 'Разблокировать';
  @override
  String get blockedUsersTitle => 'Заблокированные';
  @override
  String get noBlockedUsers => 'Нет заблокированных пользователей.';
  @override
  String get blockedLabel => 'Заблокирован';
  @override
  String get youBlockedThisPerson => 'Вы заблокировали этого человека';
  @override
  String blockConfirmTitle(String name) => 'Заблокировать $name?';
  @override
  String blockConfirmBody(String name) =>
      'Вы перестанете получать уведомления и видеть сообщения от $name в '
      'личном чате и в общих группах, а его приглашения в группы будут '
      'скрыты.\n\n'
      'Сообщения, пришедшие за время блокировки, не появятся даже после '
      'разблокировки.\n\n'
      '$name об этом не узнает. В общих группах он останется и будет '
      'получать ваши сообщения.';
  @override
  String get errUserBlocked => 'Этот пользователь заблокирован.';

  @override
  String get report => 'Пожаловаться';
  @override
  String get reportUserTitle => 'Жалоба на пользователя';
  @override
  String get reportGroupTitle => 'Жалоба на группу';
  @override
  String get reportMessageTitle => 'Жалоба на сообщение';
  @override
  String get reportReasonTitle => 'Причина';
  @override
  String get reportReasonSpam => 'Спам';
  @override
  String get reportReasonHarassment => 'Оскорбления или травля';
  @override
  String get reportReasonViolence => 'Насилие или угрозы';
  @override
  String get reportReasonSexualContent => 'Сексуальный контент';
  @override
  String get reportReasonChildSafety => 'Безопасность детей';
  @override
  String get reportReasonOtherIllegal => 'Другое нарушение закона';
  @override
  String get reportReasonOther => 'Другое';
  @override
  String get reportCommentLabel => 'Комментарий (необязательно)';
  @override
  String get reportCommentHint => 'Опишите, что произошло';
  @override
  String get reportMessagesTitle => 'Сообщения для жалобы (необязательно)';
  @override
  String reportMessagesSelectedCount(int count, int max) =>
      'Выбрано $count из $max';
  @override
  String get reportAddMessages => 'Выбрать сообщения';
  @override
  String get reportNoMessagesAvailable =>
      'Нет текстовых сообщений, которые можно приложить.';
  @override
  String get reportMessagesLimitReached =>
      'Можно приложить не более 10 сообщений.';
  @override
  String get reportDisclosure =>
      'Выбранные тексты сообщений уйдут оператору TwoTins в открытом виде. '
      'Остальная переписка остаётся зашифрованной. Фото и файлы не '
      'отправляются. Жалоба хранится 90 дней. Человек о ней не узнает.';
  @override
  String get reportPreviewAction => 'Проверить и отправить';
  @override
  String get reportPreviewTitle => 'Предпросмотр жалобы';
  @override
  String get reportPreviewTarget => 'На кого жалоба';
  @override
  String get reportPreviewGroup => 'Группа';
  @override
  String get reportPreviewReason => 'Причина';
  @override
  String get reportPreviewComment => 'Комментарий';
  @override
  String get reportPreviewMessages => 'Сообщения';
  @override
  String get reportPreviewNoMessages => 'Сообщения не приложены';
  @override
  String get reportMessageTruncated => 'Обрезано до 4000 символов';
  @override
  String get reportEditAction => 'Изменить';
  @override
  String get reportSubmitAction => 'Отправить жалобу';
  @override
  String get reportSentTitle => 'Жалоба отправлена';
  @override
  String get reportSentBody =>
      'Спасибо. Оператор TwoTins рассмотрит жалобу.';
  @override
  String reportOfferBlock(String name) => 'Заблокировать $name?';
  @override
  String get done => 'Готово';
  @override
  String get errReportRateLimited =>
      'На сегодня лимит жалоб исчерпан. Попробуйте завтра.';
  @override
  String get errNotAContact =>
      'Этот пользователь не в списке контактов и общих групп.';
  @override
  String get errAccountSuspended =>
      'Аккаунт приостановлен за нарушение правил. Войти и зарегистрироваться '
      'на этот email нельзя.';

  @override
  String get devPasskeyBanner => 'DEV passkey — не для реальных данных';
}

/// минута / минуты / минут
String _minutes(int n) {
  final mod10 = n % 10, mod100 = n % 100;
  if (mod10 == 1 && mod100 != 11) return 'минуту';
  if (mod10 >= 2 && mod10 <= 4 && (mod100 < 12 || mod100 > 14)) {
    return 'минуты';
  }
  return 'минут';
}
