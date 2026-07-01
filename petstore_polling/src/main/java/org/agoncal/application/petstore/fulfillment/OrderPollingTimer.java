package org.agoncal.application.petstore.fulfillment;

import org.agoncal.application.petstore.model.PurchaseOrder;
import org.agoncal.application.petstore.service.OrderFulfillmentService;

import javax.annotation.PostConstruct;
import javax.annotation.Resource;
import javax.ejb.*;
import javax.persistence.EntityManager;
import javax.persistence.PersistenceContext;
import javax.sql.DataSource;
import java.sql.Connection;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.List;

/**
 * VERSION A — POLLING architecture.
 *
 * A singleton timer that, at a fixed interval, queries the database for orders in
 * PENDING status and fulfils them — regardless of whether any new order has
 * actually arrived. This is the defining characteristic of the polling design and
 * mirrors Edora's polling worker (and the SQL-transport polling behaviour of
 * MassTransit).
 *
 * The polling interval (ms) is configurable via PETSTORE_POLL_INTERVAL_MS so it can
 * be treated as an experimental knob. Default: 1000 ms.
 */
@Singleton
@Startup
@ConcurrencyManagement(ConcurrencyManagementType.CONTAINER)
public class OrderPollingTimer
{

   @Resource
   private TimerService timerService;

   @PersistenceContext(unitName = "applicationPetstorePU")
   private EntityManager em;

   // Direct datasource handle, used only to create/drop the status index via DDL
   // (the indexing-effect knob); EM is kept for the poll query itself.
   @Resource(lookup = "java:jboss/datasources/ExampleDS")
   private DataSource dataSource;

   @EJB
   private OrderFulfillmentService fulfillmentService;

   // Current interval (ms). Volatile so the REST control thread and the timer
   // thread see a consistent value.
   private volatile long intervalMs;

   // Whether the index on PurchaseOrder.status is currently present. Without it
   // the poll query is a full table scan whose cost grows with table size; this
   // is the knob behind the indexing-effect secondary result.
   private volatile boolean statusIndexed;

   @PostConstruct
   public void init()
   {
      // Apply the index BEFORE the first poll fires, so the very first tick is
      // measured under the configured indexing regime.
      applyStatusIndex(parseBoolEnv("PETSTORE_STATUS_INDEX", true));
      intervalMs = parseEnv("PETSTORE_POLL_INTERVAL_MS", 1000L);
      schedule(intervalMs);
   }

   /**
    * Reschedule the polling timer at a new interval WITHOUT restarting the server.
    * Lets the SLO sweep keep a single warm JVM across all freshness-SLO settings
    * (avoids the per-setting cold-start / JIT-warmup energy bias). Called from the
    * /admin/poll-interval endpoint.
    */
   public void setInterval(long ms)
   {
      this.intervalMs = ms;
      schedule(ms);
   }

   public long getInterval()
   {
      return intervalMs;
   }

   /**
    * Create or drop the index on PurchaseOrder.status at RUNTIME, so a single warm
    * JVM can be measured with the poll query backed by an index vs.\ doing a full
    * table scan. Default on (PETSTORE_STATUS_INDEX). Called from the
    * /admin/status-index endpoint for the indexing-effect runs.
    */
   public void setStatusIndex(boolean enabled)
   {
      applyStatusIndex(enabled);
   }

   public boolean isStatusIndexed()
   {
      return statusIndexed;
   }

   private void schedule(long ms)
   {
      for (Timer t : timerService.getTimers())
         t.cancel();
      timerService.createIntervalTimer(0L, ms, new TimerConfig(null, false));
   }

   @Timeout
   public void poll(Timer timer)
   {
      List<PurchaseOrder> pending = em.createNamedQuery(PurchaseOrder.FIND_BY_STATUS, PurchaseOrder.class)
               .setParameter("status", PurchaseOrder.STATUS_PENDING)
               .setMaxResults(500)
               .getResultList();

      for (PurchaseOrder order : pending)
      {
         fulfillmentService.fulfill(order.getId());
      }
   }

   private static long parseEnv(String name, long def)
   {
      String v = System.getenv(name);
      try
      {
         return (v == null || v.isEmpty()) ? def : Long.parseLong(v.trim());
      }
      catch (NumberFormatException e)
      {
         return def;
      }
   }

   private static boolean parseBoolEnv(String name, boolean def)
   {
      String v = System.getenv(name);
      if (v == null || v.isEmpty())
         return def;
      v = v.trim().toLowerCase();
      return v.equals("1") || v.equals("true") || v.equals("on") || v.equals("yes");
   }

   /**
    * Create or drop the H2 index on purchase_order(status). Uses a direct datasource
    * connection (DDL on H2 auto-commits), which keeps the JTA poll transaction
    * untouched. Idempotent via IF [NOT] EXISTS.
    */
   private void applyStatusIndex(boolean enabled)
   {
      final String ddl = enabled
            ? "CREATE INDEX IF NOT EXISTS idx_po_status ON purchase_order(status)"
            : "DROP INDEX IF EXISTS idx_po_status";
      try (Connection c = dataSource.getConnection(); Statement st = c.createStatement())
      {
         st.execute(ddl);
         statusIndexed = enabled;
      }
      catch (SQLException e)
      {
         throw new RuntimeException("status-index DDL failed: " + ddl, e);
      }
   }
}
