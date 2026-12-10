package com.nyadesk.android.net

/**
 * Controller-side file transfer operations exposed by [GoNetTransport].
 *
 * The Go engine tracks the transfer state machine and the QUIC file stream;
 * callers only stream bytes after [FileTransferListener] reports `file_accept`.
 */
interface FileTransferTransport {
    fun setFileListener(listener: FileTransferListener?)
    fun fileSendBegin(transferId: String, name: String, size: Long, sha256Hex: String): Boolean
    fun fileSendChunk(data: ByteArray, length: Int): Boolean
    fun fileSendEnd(): Boolean
    fun fileSendCancel(): Boolean
}

/** Receives one protocol.md §2.6 file transfer control message from the Go engine. */
fun interface FileTransferListener {
    fun onFileEvent(sessionId: Long, action: String, payloadJson: ByteArray)
}
