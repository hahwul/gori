require "sqlite3"

# SQLite's incremental BLOB API reads an interval without first materializing the
# entire column in SQLite (as substr would) or copying it into a Crystal Slice.
lib LibSQLite3
  type Blob = Void*
  fun blob_open = sqlite3_blob_open(SQLite3, UInt8*, UInt8*, UInt8*, Int64, Int32, Blob*) : Int32
  fun blob_read = sqlite3_blob_read(Blob, UInt8*, Int32, Int32) : Int32
  fun blob_close = sqlite3_blob_close(Blob) : Int32
end

module Gori
  class Store
    alias BodyParts = {Bytes?, Bytes?, Bool}
    record BodyWindow, bytes : Bytes, total : Int32, truncated : Bool, skipped : Int32

    # Keep small values in the SELECT. For a BLOB SQLite can answer length()
    # from the record header without loading the value. Legacy TEXT requests
    # need the byte-preserving cast even when they contain embedded NULs.
    private record BodyColumn, table : String, column : String, sql : String do
      def self.build(table, column, head, truncated)
        value = column == "request" ? "CAST(request AS BLOB)" : column
        sql = "SELECT #{head}, #{truncated}, length(#{column}), " \
              "CASE WHEN typeof(#{column}) != 'blob' OR length(#{column}) <= 16384 THEN #{value} END " \
              "FROM #{table} WHERE id = ?"
        new(table, column, sql)
      end

      def open(conn, id, size, &)
        rc = LibSQLite3.blob_open(conn, "main", table, column, id, 0, out handle)
        raise SQLite3::Exception.new(conn) unless rc == 0
        begin
          yield BodyBlob.new(conn, handle, size)
        ensure
          LibSQLite3.blob_close(handle)
        end
      end
    end

    private FLOW_REQUEST  = BodyColumn.build("flows", "request_body", "request_head", "request_body_truncated")
    private FLOW_RESPONSE = BodyColumn.build("flows", "response_body", "response_head", "response_body_truncated")
    private TAB_REQUEST   = BodyColumn.build("repeaters", "request", "NULL", "0")
    private TAB_RESPONSE  = BodyColumn.build("repeaters", "response_body", "response_head", "0")

    # A request window spans head + body. A response window spans the body
    # alone. The caller inspects the head (a bounded wire prefix for a tab)
    # and tells us how many leading bytes to omit, or declines the window
    # with nil when the view requires the entire message. In that case, or
    # for small values already read inline, return the original parts.
    def body_window(id : Int64, *, request : Bool, repeater : Bool, offset : Int64, limit : Int32,
                    & : Bytes -> Int32?) : (BodyWindow | BodyParts)?
      raise ArgumentError.new("invalid body range") if offset < 0 || limit < 0
      column = body_column(request, repeater)
      @db.query(column.sql, id) do |rs|
        return nil unless rs.move_next
        head = rs.read(Bytes?)
        truncated = rs.read(Int64) != 0
        size = rs.read(Int32?)
        inline = rs.read(Bytes?)
        # Missing responses and pending streams with separate live chunks
        # belong to the normal whole-message reader.
        return nil unless head || (request && repeater)
        return {head, inline, truncated} if inline || (request && size.nil?)
        return nil unless size
        # Keep the SELECT positioned on its row. Opening the BLOB on that
        # same connection pins the head, flag and bytes to one WAL snapshot.
        conn = rs.statement.connection.as(SQLite3::Connection)
        return column.open(conn, id, size) do |blob|
          blob.window(head, request, truncated, offset, limit) { |probe| yield probe }
        end
      end
      nil
    end

    private def body_column(request, repeater) : BodyColumn
      if repeater
        request ? TAB_REQUEST : TAB_RESPONSE
      else
        request ? FLOW_REQUEST : FLOW_RESPONSE
      end
    end

    private record BodyBlob, conn : SQLite3::Connection, handle : LibSQLite3::Blob, size : Int32 do
      def window(head, request, truncated, offset, limit, &) : BodyWindow | BodyParts
        # A Repeater request stores the head and body in a single column.
        probe = head || read(0, Math.min(size, 4096))
        skip = yield probe
        return {head, read(0, size), truncated} unless skip
        unless 0 <= skip <= probe.size && (request || skip.zero?)
          raise ArgumentError.new("invalid body prefix")
        end

        # Count in the visible bytes, then translate back to the wire offset.
        # Only a flow request can straddle two columns.
        prefix = request && head ? head : Bytes.empty
        total = prefix.size + size - skip
        start = Math.min(offset, total).to_i
        count = Math.min(limit, total - start)
        pos = start + skip
        head_count = (prefix.size - pos).clamp(0, count)
        tail = read(Math.max(0, pos - prefix.size), count - head_count)
        bytes = head_count > 0 ? prefix[pos, head_count] + tail : tail
        BodyWindow.new(bytes, total, truncated, skip)
      end

      private def read(offset, count) : Bytes
        return Bytes.empty if count.zero?
        bytes = Bytes.new(count)
        rc = LibSQLite3.blob_read(handle, bytes, count, offset)
        raise SQLite3::Exception.new(conn) unless rc == 0
        bytes
      end
    end
  end
end
