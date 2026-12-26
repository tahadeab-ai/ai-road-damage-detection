package ai.velopath.roadguard

import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel

class MainActivity : FlutterActivity(), EventChannel.StreamHandler, LocationListener {
    private val manager by lazy { getSystemService(LOCATION_SERVICE) as LocationManager }
    private var events: EventChannel.EventSink? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "velopath/location")
            .setStreamHandler(this)
    }

    override fun onListen(arguments: Any?, sink: EventChannel.EventSink) {
        events = sink
        startLocation()
    }

    private fun startLocation() {
        if (events == null) return
        try {
            val provider = if (checkSelfPermission(android.Manifest.permission.ACCESS_FINE_LOCATION)
                == android.content.pm.PackageManager.PERMISSION_GRANTED &&
                manager.isProviderEnabled(LocationManager.GPS_PROVIDER)
            ) LocationManager.GPS_PROVIDER else LocationManager.NETWORK_PROVIDER
            manager.requestLocationUpdates(provider, 1000L, 5f, this)
        } catch (e: SecurityException) {
            events?.error("permission", "Location access unavailable", null)
        } catch (e: IllegalArgumentException) {
            events?.error("provider", "Location provider unavailable", null)
        }
    }

    override fun onLocationChanged(location: Location) {
        events?.success(listOf(location.latitude, location.longitude, location.speed.toDouble()))
    }

    override fun onProviderDisabled(provider: String) { events?.success(null) }
    override fun onProviderEnabled(provider: String) {}
    @Deprecated("Legacy Android callback")
    override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) {}

    override fun onCancel(arguments: Any?) {
        events = null
        manager.removeUpdates(this)
    }

    override fun onPause() {
        manager.removeUpdates(this)
        super.onPause()
    }

    override fun onResume() {
        super.onResume()
        startLocation()
    }
}
