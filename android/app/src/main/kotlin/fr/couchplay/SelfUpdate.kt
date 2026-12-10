package fr.couchplay

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.content.pm.PackageInstaller.SessionParams
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.annotation.RequiresApi
import io.flutter.plugin.common.MethodChannel
import java.io.File
import kotlin.concurrent.thread

/// Canal `couchplay/update` du moteur vivant (MainActivity), `null` sans
/// lui : le récepteur y envoie le statut.
internal var updateChannel: MethodChannel? = null

/// Mise à jour de soi sans l'écran de confirmation d'Android (Android 12+,
/// D-111) : une session PackageInstaller de l'app elle-même, préparée (APK
/// copié dedans) puis validée à part, pour que la validation reste rapide.
/// La session vit dans le système : elle survit à la mort du processus.
@RequiresApi(Build.VERSION_CODES.S)
internal class SelfUpdate(private val context: Context) {
    private val installer get() = context.packageManager.packageInstaller

    /// Rend l'id d'une session prête : [id] tel quel s'il est encore une
    /// session de l'app pas encore validée ; sinon les sessions de l'app (APK
    /// d'avant, ou session validée en quittant qui attend une confirmation
    /// d'Android) sont abandonnées et une nouvelle reçoit [apk]. La copie se
    /// fait hors du fil principal ; la réponse revient sur lui.
    fun prepare(id: Int?, apk: File, result: MethodChannel.Result) {
        val mine = installer.mySessions
        if (id != null && mine.any { it.sessionId == id && !it.isCommitted }) {
            result.success(id)
            return
        }
        val main = Handler(Looper.getMainLooper())
        thread(name = "couchplay-update") {
            val answer = runCatching {
                mine.forEach { runCatching { installer.abandonSession(it.sessionId) } }
                val params = SessionParams(SessionParams.MODE_FULL_INSTALL).apply {
                    // Seule une mise à jour de CouchPlay entre dans la session.
                    setAppPackageName(context.packageName)
                    setRequireUserAction(SessionParams.USER_ACTION_NOT_REQUIRED)
                    setSize(apk.length())
                }
                val created = installer.createSession(params)
                try {
                    installer.openSession(created).use { session ->
                        session.openWrite("couchplay.apk", 0, apk.length()).use { out ->
                            apk.inputStream().use { it.copyTo(out) }
                            session.fsync(out)
                        }
                    }
                } catch (e: Exception) {
                    runCatching { installer.abandonSession(created) }
                    throw e
                }
                created
            }
            main.post {
                answer.fold(
                    { result.success(it) },
                    { result.error("session", it.javaClass.simpleName, null) },
                )
            }
        }
    }

    /// Valide la session [id] (« Mettre à jour ») : réponse à Dart.
    fun commit(id: Int, result: MethodChannel.Result) {
        try {
            commit(id, quiet = false)
            result.success(null)
        } catch (e: Exception) {
            result.error("session", e.javaClass.simpleName, null)
        }
    }

    /// Valide la session armée [id] quand l'app part, si elle est encore
    /// une session de l'app : jamais celle d'une autre. Aucun échec ne
    /// remonte ; seul le type de l'erreur va au journal d'Android.
    fun commitArmed(id: Int) {
        try {
            if (installer.mySessions.none { it.sessionId == id }) return
            commit(id, quiet = true)
        } catch (e: Exception) {
            Log.w("CouchPlay", "Mise à jour : session armée non validée (${e.javaClass.simpleName})")
        }
    }

    /// Valide la session [id] : Android installe, puis tue l'app. Le statut
    /// arrive à [UpdateStatusReceiver] par un PendingIntent explicite (vers
    /// ce récepteur seul) et mutable (Android y écrit le statut). [quiet] :
    /// l'app part, l'écran d'Android ne s'ouvre jamais. Échec : la session
    /// est abandonnée, l'erreur relancée.
    private fun commit(id: Int, quiet: Boolean) {
        val status = PendingIntent.getBroadcast(
            context,
            id,
            Intent(context, UpdateStatusReceiver::class.java)
                .putExtra(UpdateStatusReceiver.EXTRA_QUIET, quiet),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE,
        )
        try {
            // Id inconnu ou d'une autre app : SecurityException.
            installer.openSession(id).use { it.commit(status.intentSender) }
        } catch (e: Exception) {
            // Pas de copie de l'APK laissée dans le système.
            runCatching { installer.abandonSession(id) }
            throw e
        }
    }
}

/// Statut d'une session validée, envoyé par Android seul : le récepteur
/// n'est pas exporté. Confirmation demandée → l'écran d'Android, ouvert
/// tant que l'app est au premier plan, jamais pour une session validée en
/// quittant ([EXTRA_QUIET]) : elle reste en attente. Le statut part vers
/// Dart (`sessionStatus`), qui choisit le repli ; sans moteur, au journal
/// d'Android seulement.
class UpdateStatusReceiver : BroadcastReceiver() {
    companion object {
        const val EXTRA_QUIET = "fr.couchplay.update.QUIET"
    }

    override fun onReceive(context: Context, intent: Intent) {
        val id = intent.getIntExtra(PackageInstaller.EXTRA_SESSION_ID, -1)
        var status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)
        if (status == PackageInstaller.STATUS_PENDING_USER_ACTION &&
            !intent.getBooleanExtra(EXTRA_QUIET, false)
        ) {
            val confirm = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableExtra(Intent.EXTRA_INTENT, Intent::class.java)
            } else {
                @Suppress("DEPRECATION")
                intent.getParcelableExtra(Intent.EXTRA_INTENT)
            }
            try {
                context.startActivity(confirm!!.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            } catch (e: Exception) {
                // Écran introuvable ou bloqué : un échec, Dart prend le repli.
                status = PackageInstaller.STATUS_FAILURE
            }
        }
        val channel = updateChannel
        if (channel != null) {
            channel.invokeMethod("sessionStatus", mapOf("id" to id, "status" to status))
        } else {
            Log.w("CouchPlay", "Mise à jour : session $id : statut $status (app fermée)")
        }
    }
}
