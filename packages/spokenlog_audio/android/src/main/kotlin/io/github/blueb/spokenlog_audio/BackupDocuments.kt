package io.github.blueb.spokenlog_audio

import android.app.Activity
import android.content.ContentResolver
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.MessageDigest

/** SAF only. Never turn provider paths into local paths or read the whole ZIP into RAM. */
internal class BackupDocuments {
    private val main = Handler(Looper.getMainLooper())
    private var pending: ((Uri?) -> Unit)? = null
    private val request = 4722

    fun cancel() {
        val callback = pending
        pending = null
        callback?.invoke(null)
    }

    fun onResult(
        code: Int,
        status: Int,
        data: Intent?,
    ): Boolean {
        if (code != request) return false
        val callback = pending
        pending = null
        callback?.invoke(if (status == Activity.RESULT_OK) data?.data else null)
        return true
    }

    fun handle(
        activity: Activity,
        call: MethodCall,
        result: MethodChannel.Result,
    ) {
        val resolver = activity.applicationContext.contentResolver
        val flags = Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION

        fun work(block: () -> Any?) {
            Thread {
                try {
                    val value = block()
                    main.post { result.success(value) }
                } catch (e: Exception) {
                    main.post { result.error("backup_failed", e.message, null) }
                }
            }.start()
        }

        fun pick(
            intent: Intent,
            block: (Uri) -> Any?,
        ) {
            if (pending != null) return result.error("busy", "Picker already open", null)
            pending = { uri -> if (uri == null) result.success(null) else work { block(uri) } }
            try {
                activity.startActivityForResult(intent, request)
            } catch (e: Exception) {
                pending = null
                result.error("picker_failed", e.message, null)
            }
        }
        when (call.method) {
            "chooseBackupFolder" -> {
                pick(
                    Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).addFlags(flags or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION),
                ) { uri ->
                    resolver.takePersistableUriPermission(uri, flags)
                    uri.toString()
                }
            }

            "forgetBackupFolder" -> {
                work {
                    val tree = Uri.parse(call.argument<String>("tree")!!)
                    resolver.releasePersistableUriPermission(tree, flags)
                    null
                }
            }

            "saveBackup" -> {
                pick(
                    Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = "application/zip"
                        putExtra(Intent.EXTRA_TITLE, call.argument<String>("name"))
                    },
                ) { uri ->
                    copyVerified(resolver, uri, File(call.argument<String>("path")!!))
                    true
                }
            }

            "autoBackup" -> {
                work {
                    val tree = Uri.parse(call.argument<String>("tree")!!)
                    val parent = DocumentsContract.buildDocumentUriUsingTree(tree, DocumentsContract.getTreeDocumentId(tree))
                    val uri =
                        checkNotNull(
                            DocumentsContract.createDocument(
                                resolver,
                                parent,
                                "application/zip",
                                call.argument<String>("name")!!,
                            ),
                        )
                    val digest = copyVerified(resolver, uri, File(call.argument<String>("path")!!))
                    // Retire only our own unchanged, older snapshot after verifying the new one.
                    val old = call.argument<String>("oldUri")?.let { Uri.parse(it) }
                    if (old != null && old != uri && old.authority == tree.authority &&
                        DocumentsContract.getTreeDocumentId(old) == DocumentsContract.getTreeDocumentId(tree)
                    ) {
                        runCatching {
                            if (checksum(resolver, old) == call.argument<String>("oldDigest")) {
                                DocumentsContract.deleteDocument(resolver, old)
                            }
                        }
                    }
                    mapOf("uri" to uri.toString(), "digest" to digest)
                }
            }
        }
    }

    private fun copyVerified(
        resolver: ContentResolver,
        uri: Uri,
        source: File,
    ): String {
        val digest = MessageDigest.getInstance("SHA-256")
        java.security.DigestInputStream(source.inputStream(), digest).use { input ->
            checkNotNull(resolver.openOutputStream(uri, "wt")).use { output -> input.copyTo(output, 131072) }
        }
        val expected = android.util.Base64.encodeToString(digest.digest(), android.util.Base64.NO_WRAP)
        check(checksum(resolver, uri) == expected) { "Incomplete backup" }
        return expected
    }

    private fun checksum(
        resolver: ContentResolver,
        uri: Uri,
    ): String {
        val digest = MessageDigest.getInstance("SHA-256")
        checkNotNull(resolver.openInputStream(uri)).use { input ->
            val buffer = ByteArray(131072)
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                digest.update(buffer, 0, count)
            }
        }
        return android.util.Base64.encodeToString(digest.digest(), android.util.Base64.NO_WRAP)
    }
}
