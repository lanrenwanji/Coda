#if os(iOS)
import CoreLocation
import Foundation

/// 二改：完整移植 lanrenwanji/coda-plugins 的 CodaBackgroundKeeper。
///
/// 实时活动播放期间用低精度定位会话保活。
/// iOS 会禁止「仅因后台播放音频而存活」的进程更新 Live Activity
/// （liveactivitiesd: Process is only playing background media so is forbidden to update activity），
/// 导致锁屏几秒后歌词/封面/声纹停止刷新。开启一个粗略定位会话后，进程拥有正常的
/// 后台执行权限，ActivityKit 本地更新可以继续生效；位置数据直接丢弃，不保存不上传。
@available(iOS 16.2, *)
final class LyraLiveBackgroundKeeper: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var wantsRunning = false

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.distanceFilter = 1000
        manager.pausesLocationUpdatesAutomatically = false
        manager.activityType = .otherNavigation
    }

    func start() {
        wantsRunning = true
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            activate()
            // 锁屏后仅 WhenInUse 可能拿不到后台定位，升级申请 Always 以持续更新实时活动
            manager.requestAlwaysAuthorization()
        case .denied, .restricted:
            break
        default:
            activate()
        }
    }

    func stop() {
        wantsRunning = false
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
    }

    private func activate() {
        guard wantsRunning else { return }
        manager.allowsBackgroundLocationUpdates = true
        manager.startUpdatingLocation()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard wantsRunning else { return }
        switch manager.authorizationStatus {
        case .authorizedWhenInUse:
            activate()
            manager.requestAlwaysAuthorization()
        case .authorizedAlways:
            activate()
        default:
            break
        }
    }
}
#endif