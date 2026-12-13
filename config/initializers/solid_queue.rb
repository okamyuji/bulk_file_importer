# 親プロセスのDB接続を引き継いだままforkすると、ワーカーのGCがその接続を片づけるときに、
# mysql2がワーカーの使用中の接続やファイルまで壊す。ワーカーを起動する前に接続を切っておく。
SolidQueue.on_start { ActiveRecord::Base.connection_handler.clear_all_connections!(:all) }
