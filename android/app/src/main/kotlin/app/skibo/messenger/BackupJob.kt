package app.skibo.messenger

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.PersistableBundle
import android.os.SystemClock

/** Android can start the existing Flutter engine when the process is gone.
 * Keep local storage independent of network constraints. Dart checks the
 * wall clock and the actual connection again before touching any backup. */
class BackupJob : JobService() {
    override fun onStartJob(params: JobParameters): Boolean {
        active[params.jobId] = this to params
        SkiboApplication.of(this).platform.invoke("backupDue", params.jobId)
        return true
    }

    override fun onStopJob(params: JobParameters): Boolean {
        active.remove(params.jobId)
        return true
    }

    companion object {
        private const val LOCAL = 7320
        private const val CLOUD = 7321
        private val active = mutableMapOf<Int, Pair<BackupJob, JobParameters>>()
        private val lastRun = mutableMapOf<Int, Long>()

        fun finish(id: Int) {
            val (job, params) = active.remove(id) ?: return
            lastRun[id] = SystemClock.elapsedRealtime()
            job.jobFinished(params, false)
        }

        fun clockChanged(context: Context) {
            // Job latency counts elapsed time. A manual clock correction
            // changes the delay even if the target wall time is unchanged.
            val scheduler = context.getSystemService(JobScheduler::class.java)
            for (id in listOf(LOCAL, CLOUD)) {
                if (!active.containsKey(id)) scheduler.cancel(id)
            }
        }

        fun plan(context: Context, card: Long?, cloud: Long?, wifi: Boolean) {
            val scheduler = context.getSystemService(JobScheduler::class.java)
            fun set(id: Int, at: Long?, network: Int) {
                if (active.containsKey(id)) return // re-planned after finish
                val pending = scheduler.getPendingJob(id)
                if (at == null) {
                    if (pending != null) scheduler.cancel(id)
                    return
                }
                if (pending?.extras?.getLong("at") == at && pending.extras.getInt("network") == network) return
                val extras = PersistableBundle().apply {
                    putLong("at", at)
                    putInt("network", network)
                }
                // Android may consider a captive or non-default network
                // usable before Dart does. Avoid immediately looping the
                // same job. A validated network still wakes Dart directly.
                val retryDelay = lastRun[id]?.let { it + 60_000L - SystemClock.elapsedRealtime() } ?: 0L
                val job = JobInfo.Builder(id, ComponentName(context, BackupJob::class.java))
                    .setPersisted(true)
                    .setExtras(extras)
                    .setMinimumLatency(maxOf(0L, at - System.currentTimeMillis(), retryDelay))
                if (network == JobInfo.NETWORK_TYPE_UNMETERED && Build.VERSION.SDK_INT >= 28) {
                    // A metered Wi-Fi access point is still Wi-Fi.
                    job.setRequiredNetwork(NetworkRequest.Builder()
                        .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                        .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                        .addTransportType(NetworkCapabilities.TRANSPORT_ETHERNET)
                        .build())
                } else {
                    job.setRequiredNetworkType(network)
                }
                scheduler.schedule(job.build())
            }
            set(LOCAL, card, JobInfo.NETWORK_TYPE_NONE)
            set(CLOUD, cloud, if (wifi) JobInfo.NETWORK_TYPE_UNMETERED else JobInfo.NETWORK_TYPE_ANY)
        }
    }
}
