/// Реестр «временного» UI, который системная кнопка «Назад» должна закрыть
/// раньше, чем навигация уйдёт с экрана (всплывающий слайдер громкости и
/// т.п. — живут в OverlayPortal, а не отдельным route, поэтому Navigator о
/// них не знает).
///
/// Без этого на ТВ «Назад» при открытом слайдере сразу закрывало
/// приложение: NavigationPanel.onPopInvoked → SystemNavigator.pop().
///
/// Использование: виджет при открытии делает [RBackDismiss.push], при
/// закрытии — [RBackDismiss.remove]; NavigationPanel первым делом зовёт
/// [RBackDismiss.dismissTop].
class RBackDismiss {
  RBackDismiss._();

  static final List<void Function()> _stack = [];

  static void push(void Function() dismiss) {
    _stack.remove(dismiss);
    _stack.add(dismiss);
  }

  static void remove(void Function() dismiss) => _stack.remove(dismiss);

  /// Закрывает верхний элемент. true — «Назад» обработан.
  static bool dismissTop() {
    if (_stack.isEmpty) return false;
    _stack.removeLast()();
    return true;
  }
}
