package org.agoncal.application.petstore.service;

import org.agoncal.application.petstore.model.PurchaseOrder;
import org.agoncal.application.petstore.util.Loggable;

import javax.ejb.LocalBean;
import javax.ejb.Stateless;
import javax.persistence.EntityManager;
import javax.persistence.PersistenceContext;

/**
 * Order fulfilment step shared by BOTH architectures (polling and event).
 *
 * The work performed here is IDENTICAL in the polling and event versions, so that
 * any measured energy difference is attributable to the *trigger* mechanism
 * (DB polling timer vs JMS/MDB) and not to the workload itself. This honours the
 * GSMM guard rail: keep everything equal, exchange only the part of interest.
 *
 * The amount of CPU work per order is configurable via the PETSTORE_WORK_ITERATIONS
 * environment variable so the "useful work" can be held constant across experiments.
 */
@Stateless
@LocalBean
@Loggable
public class OrderFulfillmentService
{

   @PersistenceContext(unitName = "applicationPetstorePU")
   private EntityManager em;

   private static final int WORK_ITERATIONS = parseEnv("PETSTORE_WORK_ITERATIONS", 50000);

   /**
    * Processes a single order: performs the (fixed) order-processing work and
    * marks the order FULFILLED. Idempotent — re-processing an already fulfilled
    * order is a no-op (important for the polling version, which may observe the
    * same row more than once under load).
    */
   public void fulfill(Long orderId)
   {
      PurchaseOrder order = em.find(PurchaseOrder.class, orderId);
      if (order == null || PurchaseOrder.STATUS_FULFILLED.equals(order.getStatus()))
         return;

      doWork(WORK_ITERATIONS);

      order.setStatus(PurchaseOrder.STATUS_FULFILLED);
      order.setFulfilledAt(System.currentTimeMillis());
      em.merge(order);
   }

   /**
    * Deterministic CPU work representing the processing of one order.
    * Pure computation (no I/O) so it is stable and reproducible across runs.
    */
   private static void doWork(int iterations)
   {
      long acc = 0L;
      for (int i = 0; i < iterations; i++)
      {
         acc += Long.rotateLeft(acc ^ (i * 2654435761L), 13) + i;
      }
      // Defeat dead-code elimination without producing output in practice.
      if (acc == Long.MIN_VALUE)
         throw new IllegalStateException("unreachable");
   }

   private static int parseEnv(String name, int def)
   {
      String v = System.getenv(name);
      try
      {
         return (v == null || v.isEmpty()) ? def : Integer.parseInt(v.trim());
      }
      catch (NumberFormatException e)
      {
         return def;
      }
   }
}
