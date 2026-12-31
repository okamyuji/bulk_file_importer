# typed: true

# tapiocaはMonitorをThread::Monitorの名前で書き出すが、Sorbetの標準RBIにはその別名がない。
class Thread
  Monitor = ::Monitor
end
