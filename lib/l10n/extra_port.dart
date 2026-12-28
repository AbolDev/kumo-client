// The text shown when Kumo moves its proxy port, or asks to close the program that holds it.

const extraPortEn = <String, String>{
  'proxyPortBusy': 'Another program is using port {old}, so Kumo could not listen on it. The proxy port is now {port}.',
  'proxyPortMoved': 'Windows keeps port {old} for itself (Hyper-V, WSL or Docker), so Kumo could not listen on it. The proxy port is now {port}.',
  'portConflictTitle': 'Port {port} is in use',
  'portConflictBody': '{name} (process {pid}) is using port {port}, the proxy port. Close it so that Kumo can use this port? Anything it was doing will stop.',
  'portConflictClose': 'Close it',
  'portConflictOther': 'Use another port',
  'proxyPortFreed': '{name} was closed, and Kumo now uses port {port}.',
  'lanPortBusy': 'Port {port} is used by another program, so other devices on your network cannot use Kumo now. Choose another port for sharing in the settings.',
};

const extraPortFa = <String, String>{
  'proxyPortBusy': 'برنامه‌ی دیگری از پورت {old} استفاده می‌کند و Kumo نمی‌توانست روی آن گوش بدهد. پورت پروکسی حالا {port} است.',
  'proxyPortMoved': 'ویندوز پورت {old} را برای خودش نگه داشته است (Hyper-V، WSL یا Docker) و Kumo نمی‌توانست روی آن گوش بدهد. پورت پروکسی حالا {port} است.',
  'portConflictTitle': 'پورت {port} مشغول است',
  'portConflictBody': '{name} (پردازش {pid}) از پورت {port}، یعنی پورت پروکسی، استفاده می‌کند. بسته شود تا Kumo بتواند از این پورت استفاده کند؟ کارهایی که انجام می‌داد متوقف می‌شود.',
  'portConflictClose': 'ببند',
  'portConflictOther': 'پورت دیگری بگیر',
  'proxyPortFreed': '{name} بسته شد و Kumo حالا از پورت {port} استفاده می‌کند.',
  'lanPortBusy': 'برنامه‌ی دیگری از پورت {port} استفاده می‌کند، پس دستگاه‌های دیگر شبکه فعلاً نمی‌توانند از Kumo استفاده کنند. در تنظیمات پورت دیگری برای اشتراک‌گذاری انتخاب کنید.',
};

const extraPortRu = <String, String>{
  'proxyPortBusy': 'Другая программа использует порт {old}, поэтому Kumo не смогла его слушать. Порт прокси теперь {port}.',
  'proxyPortMoved': 'Windows зарезервировала порт {old} для себя (Hyper-V, WSL или Docker), и Kumo не могла его слушать. Порт прокси теперь {port}.',
  'portConflictTitle': 'Порт {port} занят',
  'portConflictBody': '{name} (процесс {pid}) использует порт {port}, порт прокси. Закрыть программу, чтобы Kumo могла занять этот порт? Всё, что она делала, остановится.',
  'portConflictClose': 'Закрыть',
  'portConflictOther': 'Взять другой порт',
  'proxyPortFreed': '{name} закрыта, Kumo теперь использует порт {port}.',
  'lanPortBusy': 'Порт {port} занят другой программой, поэтому другие устройства сети пока не могут пользоваться Kumo. Выберите в настройках другой порт для общего доступа.',
};

const extraPortVi = <String, String>{
  'proxyPortBusy': 'Một chương trình khác đang dùng cổng {old} nên Kumo không thể lắng nghe trên đó. Cổng proxy hiện là {port}.',
  'proxyPortMoved': 'Windows giữ cổng {old} cho riêng mình (Hyper-V, WSL hoặc Docker) nên Kumo không thể lắng nghe trên đó. Cổng proxy hiện là {port}.',
  'portConflictTitle': 'Cổng {port} đang bận',
  'portConflictBody': '{name} (tiến trình {pid}) đang dùng cổng {port}, cổng proxy. Đóng nó để Kumo dùng được cổng này? Việc nó đang làm sẽ dừng lại.',
  'portConflictClose': 'Đóng',
  'portConflictOther': 'Dùng cổng khác',
  'proxyPortFreed': '{name} đã được đóng, Kumo hiện dùng cổng {port}.',
  'lanPortBusy': 'Cổng {port} đang được chương trình khác dùng nên các thiết bị khác trong mạng chưa thể dùng Kumo. Hãy chọn cổng chia sẻ khác trong phần cài đặt.',
};

const extraPortZh = <String, String>{
  'proxyPortBusy': '端口 {old} 正被其他程序占用，Kumo 无法监听。代理端口已改为 {port}。',
  'proxyPortMoved': 'Windows 保留了端口 {old}（用于 Hyper-V、WSL 或 Docker），Kumo 无法监听该端口。代理端口已改为 {port}。',
  'portConflictTitle': '端口 {port} 已被占用',
  'portConflictBody': '{name}（进程 {pid}）正在使用代理端口 {port}。要关闭它，让 Kumo 使用此端口吗？它正在做的事情会停止。',
  'portConflictClose': '关闭',
  'portConflictOther': '使用其他端口',
  'proxyPortFreed': '{name} 已关闭，Kumo 现在使用端口 {port}。',
  'lanPortBusy': '端口 {port} 正被其他程序占用，网络中的其他设备暂时无法使用 Kumo。请在设置中为共享选择其他端口。',
};

const extraPortAr = <String, String>{
  'proxyPortBusy': 'برنامج آخر يستخدم المنفذ {old} لذلك لم يستطع Kumo الاستماع عليه. منفذ الوكيل الآن {port}.',
  'proxyPortMoved': 'يحتفظ Windows بالمنفذ {old} لنفسه (Hyper-V أو WSL أو Docker) لذلك لم يستطع Kumo الاستماع عليه. منفذ الوكيل الآن {port}.',
  'portConflictTitle': 'المنفذ {port} مشغول',
  'portConflictBody': '{name} (العملية {pid}) يستخدم المنفذ {port}، منفذ الوكيل. هل تريد إغلاقه ليستخدم Kumo هذا المنفذ؟ سيتوقف ما كان يفعله.',
  'portConflictClose': 'أغلقه',
  'portConflictOther': 'استخدم منفذًا آخر',
  'proxyPortFreed': 'تم إغلاق {name} ويستخدم Kumo الآن المنفذ {port}.',
  'lanPortBusy': 'يستخدم برنامج آخر المنفذ {port}، لذلك لا تستطيع أجهزة الشبكة الأخرى استخدام Kumo الآن. اختر منفذًا آخر للمشاركة في الإعدادات.',
};