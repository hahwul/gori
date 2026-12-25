require "sqlite3"

lib LibSQLite3
  fun progress_handler = sqlite3_progress_handler(db : SQLite3, steps : Int32,
                                                  callback : Void* -> Int32, data : Void*) : Void
end

module Gori
  class Store
    class QueryCancelled < Exception
    end

    # Opt-in cooperative reads (P6). Only the query's exclusively checked-out
    # connection gets a handler; the writer and other readers never inherit it.
    class QueryControl
      # VDBE operations between two looks at the clock. A row costs a dozen or two, and one that
      # has its bodies decoded and matched can take a millisecond.
      STEPS = 100
      SLICE = 4.milliseconds

      getter? cancelled = false
      @last_yield = Time.instant

      # `cancelled_by`: a caller's own cancellation question (an MCP call's), asked once per
      # yield slice so a query reads it without the caller having to hold this token.
      def initialize(@cancelled_by : Proc(Bool)? = nil)
      end

      def cancel : Nil
        @cancelled = true
      end

      def check! : Nil
        cancel if @cancelled_by.try(&.call)
        raise QueryCancelled.new("query cancelled") if @cancelled
      end

      def progress : Int32
        return 1 if @cancelled
        if Time.instant - @last_yield >= SLICE
          Fiber.yield
          @last_yield = Time.instant
          cancel if @cancelled_by.try(&.call)
        end
        @cancelled ? 1 : 0
      end

      CALLBACK = ->(data : Void*) { Box(QueryControl).unbox(data).progress }
    end

    # Count operations, not just tokens: callers may share a cancellation token
    # across reads. Finishing one must not hide the others from Store#close.
    @controlled_reads = Hash(QueryControl, Int32).new(0)

    # A query that reads bodies gets a control of its own when the caller brought none: it can
    # decompress every flow in the project, on the thread that proxies (P6).
    #
    # The block is untyped on purpose: `& : DB::ResultSet ->` stops the compiler (1.22.3, "trying
    # to downcast DB::ResultSet+") in a program that loads the Store and little else.
    private def controlled_query(sql : String, args : Array(DB::Any), control : QueryControl?,
                                 &) : Nil
      control ||= QueryControl.new if sql.includes?(BodyMatchFn::NAME)
      hold_control(control) if control
      begin
        @db.using_connection do |conn|
          control.try(&.check!)
          sqlite = conn.as(SQLite3::Connection)
          begin
            sqlite.gori_query_control(control) if control
            conn.query(sql, args: args) { |rs| yield rs }
            control.try(&.check!)
          ensure
            # ResultSet#close resets interrupted statements before this handler is
            # removed, so cached statements remain reusable and safe to finalize.
            sqlite.gori_query_control(nil) if control
          end
        end
      rescue ex
        control.try(&.check!)
        raise ex
      ensure
        release_control(control) if control
      end
    end

    # `Store#close` cancels every held control and waits until none is. A read made of several
    # queries holds its own from the first to the last (`page_routes`), so it cannot go on asking
    # a store that closed between two of them.
    private def hold_control(control : QueryControl) : Nil
      raise QueryCancelled.new("store closed") if @closed
      control.check!
      @controlled_reads[control] += 1
    end

    private def release_control(control : QueryControl) : Nil
      remaining = @controlled_reads[control] - 1
      if remaining == 0
        @controlled_reads.delete(control)
      else
        @controlled_reads[control] = remaining
      end
    end
  end
end

class SQLite3::Connection
  # Keep the boxed callback context rooted until SQLite no longer holds its pointer.
  @gori_query_context : Pointer(Void) = Pointer(Void).null

  def gori_query_control(control : Gori::Store::QueryControl?) : Nil
    if control
      @gori_query_context = Box.box(control)
      LibSQLite3.progress_handler(@db, Gori::Store::QueryControl::STEPS,
        Gori::Store::QueryControl::CALLBACK, @gori_query_context)
    else
      LibSQLite3.progress_handler(@db, 0, Gori::Store::QueryControl::CALLBACK, Pointer(Void).null)
      @gori_query_context = Pointer(Void).null
    end
  end
end
