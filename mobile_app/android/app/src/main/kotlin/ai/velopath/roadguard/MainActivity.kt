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
    private var resumed = false
    private var locationActive = false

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
        if (events == null || !resumed || locationActive) return
        try {
            val provider = if (checkSelfPermission(android.Manifest.permission.ACCESS_FINE_LOCATION)
                == android.content.pm.PackageManager.PERMISSION_GRANTED &&
                manager.isProviderEnabled(LocationManager.GPS_PROVIDER)
            ) LocationManager.GPS_PROVIDER else LocationManager.NETWORK_PROVIDER
            manager.requestLocationUpdates(provider, 1000L, 5f, this)
            locationActive = true
        } catch (e: SecurityException) {
            events?.error("permission", "Location access unavailable", null)
        } catch (e: IllegalArgumentException) {
            events?.error("provider", "Location provider unavailable", null)
        }
    }

    override fun onLocationChanged(location: Location) {
        if (resumed && locationActive) {
            events?.success(listOf(location.latitude, location.longitude, location.speed.toDouble()))
        }
    }

    override fun onProviderDisabled(provider: String) {
        if (resumed && locationActive) events?.success(null)
    }
    override fun onProviderEnabled(provider: String) {}
    @Deprecated("Legacy Android callback")
    override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) {}

    override fun onCancel(arguments: Any?) {
        events = null
        stopLocation()
    }

    private fun stopLocation() {
        if (!locationActive) return
        locationActive = false
        manager.removeUpdates(this)
    }

    override fun onPause() {
        resumed = false
        // GPS no longer updates while paused. Revoke the previously shown fix.
        events?.success(null)
        stopLocation()
        super.onPause()
    }

    override fun onResume() {
        super.onResume()
        resumed = true
        startLocation()
    }
}
