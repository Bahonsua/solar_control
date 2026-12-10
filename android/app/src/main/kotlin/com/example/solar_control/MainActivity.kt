package com.example.solar_control

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val channelName = "solar_control/harvest_storage"
    private val preferencesName = "harvest_storage"
    private val folderUriKey = "folder_uri"
    private val fileName = "harvest.csv"
    private val folderRequestCode = 7412
    private var pendingFolderResult: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "selectHarvestFolder" -> selectHarvestFolder(result)
                    "hasHarvestFolder" -> result.success(savedFolderUri() != null)
                    "readHarvestFile" -> readHarvestFile(result)
                    "writeHarvestFile" -> {
                        val contents = call.arguments as? String
                        if (contents == null) {
                            result.error("INVALID_ARGUMENT", "CSV content is required.", null)
                        } else {
                            writeHarvestFile(contents, result)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun selectHarvestFolder(result: MethodChannel.Result) {
        if (pendingFolderResult != null) {
            result.error("PICKER_BUSY", "The folder picker is already open.", null)
            return
        }

        pendingFolderResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PREFIX_URI_PERMISSION,
            )
        }
        startActivityForResult(intent, folderRequestCode)
    }

    @Deprecated("Deprecated in Android")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != folderRequestCode) return

        val result = pendingFolderResult
        pendingFolderResult = null
        if (result == null) return
        if (resultCode != Activity.RESULT_OK || data?.data == null) {
            result.success(false)
            return
        }

        try {
            val uri = data.data!!
            val flags = data.flags and
                (Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
            contentResolver.takePersistableUriPermission(uri, flags)
            getSharedPreferences(preferencesName, MODE_PRIVATE)
                .edit()
                .putString(folderUriKey, uri.toString())
                .apply()
            result.success(true)
        } catch (error: SecurityException) {
            result.error("FOLDER_PERMISSION", error.message, null)
        }
    }

    private fun savedFolderUri(): Uri? {
        val value = getSharedPreferences(preferencesName, MODE_PRIVATE)
            .getString(folderUriKey, null) ?: return null
        return Uri.parse(value)
    }

    private fun harvestFileUri(folderUri: Uri, create: Boolean): Uri? {
        val treeDocumentId = DocumentsContract.getTreeDocumentId(folderUri)
        val treeDocumentUri =
            DocumentsContract.buildDocumentUriUsingTree(folderUri, treeDocumentId)
        val childrenUri =
            DocumentsContract.buildChildDocumentsUriUsingTree(folderUri, treeDocumentId)

        contentResolver.query(
            childrenUri,
            arrayOf(
                DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            ),
            null,
            null,
            null,
        )?.use { cursor ->
            while (cursor.moveToNext()) {
                val name = cursor.getString(1)
                if (name == fileName) {
                    val documentId = cursor.getString(0)
                    return DocumentsContract.buildDocumentUriUsingTree(folderUri, documentId)
                }
            }
        }

        if (!create) return null
        return DocumentsContract.createDocument(
            contentResolver,
            treeDocumentUri,
            "text/csv",
            fileName,
        )
    }

    private fun readHarvestFile(result: MethodChannel.Result) {
        try {
            val folderUri = savedFolderUri()
                ?: throw IllegalStateException("Select the Harvest folder first.")
            val fileUri = harvestFileUri(folderUri, create = false)
            if (fileUri == null) {
                result.success(null)
                return
            }

            val contents = contentResolver.openInputStream(fileUri)
                ?.bufferedReader(Charsets.UTF_8)
                ?.use { it.readText() }
                ?: throw IllegalStateException("Could not read harvest.csv.")
            result.success(contents)
        } catch (error: Exception) {
            result.error("HARVEST_READ", error.message, null)
        }
    }

    private fun writeHarvestFile(contents: String, result: MethodChannel.Result) {
        try {
            val folderUri = savedFolderUri()
                ?: throw IllegalStateException("Select the Harvest folder first.")
            val fileUri = harvestFileUri(folderUri, create = true)
                ?: throw IllegalStateException("Could not create harvest.csv.")
            val output = contentResolver.openOutputStream(fileUri, "wt")
                ?: throw IllegalStateException("Could not open harvest.csv for writing.")
            output.bufferedWriter(Charsets.UTF_8).use { it.write(contents) }
            result.success(null)
        } catch (error: Exception) {
            result.error("HARVEST_WRITE", error.message, null)
        }
    }
}
