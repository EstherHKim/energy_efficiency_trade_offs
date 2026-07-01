package org.agoncal.application.petstore.rest;

import io.swagger.annotations.Api;
import io.swagger.annotations.ApiOperation;
import org.agoncal.application.petstore.messaging.OrderEventPublisher;
import org.agoncal.application.petstore.model.PurchaseOrder;
import org.agoncal.application.petstore.service.PurchaseOrderService;
import org.agoncal.application.petstore.util.Loggable;

import javax.ejb.EJB;
import javax.ejb.Stateless;
import javax.persistence.EntityManager;
import javax.persistence.PersistenceContext;
import javax.ws.rs.*;
import javax.ws.rs.core.MediaType;
import javax.ws.rs.core.Response;
import java.util.Collections;
import java.util.List;
import java.util.Locale;

/**
 * REST entry point for placing and inspecting orders (workload generator target).
 *
 * VERSION B — EVENT.
 * Placing an order persists it in PENDING status (identical to version A) and then
 * publishes an "order placed" event to a JMS queue. A message-driven bean
 * ({@link org.agoncal.application.petstore.messaging.OrderFulfillmentMDB}) consumes
 * the event and fulfils the order immediately. No DB polling is involved.
 */
@Stateless
@Path("/orders")
@Loggable
@Api("PurchaseOrder")
public class PurchaseOrderEndpoint
{

   @EJB
   private PurchaseOrderService orderService;

   @EJB
   private OrderEventPublisher eventPublisher;

   @PersistenceContext(unitName = "applicationPetstorePU")
   private EntityManager em;

   @POST
   @Produces(MediaType.APPLICATION_JSON)
   @ApiOperation("Places a new order (PENDING) and publishes an order-placed event.")
   public Response placeOrder(@QueryParam("itemId") @DefaultValue("1000") Long itemId,
                              @QueryParam("quantity") @DefaultValue("1") int quantity)
   {
      Long id = orderService.submitOrder(itemId, quantity);
      // VERSION B: the ONLY architectural difference from version A — publish an event
      // instead of relying on a polling timer.
      eventPublisher.publishOrderPlaced(id);
      return Response.accepted().entity("{\"id\":" + id + ",\"status\":\"PENDING\"}").build();
   }

   @GET
   @Path("/{id:[0-9]+}")
   @Produces(MediaType.APPLICATION_JSON)
   @ApiOperation("Returns the status of an order")
   public Response getOrder(@PathParam("id") Long id)
   {
      PurchaseOrder o = em.find(PurchaseOrder.class, id);
      if (o == null)
         return Response.status(Response.Status.NOT_FOUND).build();
      return Response.ok("{\"id\":" + id + ",\"status\":\"" + o.getStatus() + "\"}").build();
   }

   @GET
   @Path("/stats")
   @Produces(MediaType.APPLICATION_JSON)
   @ApiOperation("Returns counts of pending and fulfilled orders (useful-work verification)")
   public Response stats()
   {
      long pending = countByStatus(PurchaseOrder.STATUS_PENDING);
      long fulfilled = countByStatus(PurchaseOrder.STATUS_FULFILLED);
      return Response.ok("{\"pending\":" + pending + ",\"fulfilled\":" + fulfilled + "}").build();
   }

   @DELETE
   @Path("/reset")
   @Produces(MediaType.APPLICATION_JSON)
   @ApiOperation("Test-only: deletes ALL purchase orders + order lines (catalog/customers preserved). "
            + "Call between measurement runs to keep accumulated DB state bounded (avoids heap/GC drift).")
   public Response resetOrders()
   {
      // Native deletes in FK-safe order: join table -> order_line -> purchase_order.
      // Catalog (item, customer, category, country, product) is intentionally preserved
      // so seeded customer 1000 / items remain available for subsequent orders.
      int unlinked = em.createNativeQuery("DELETE FROM t_order_order_line").executeUpdate();
      int lines    = em.createNativeQuery("DELETE FROM order_line").executeUpdate();
      int orders   = em.createNativeQuery("DELETE FROM purchase_order").executeUpdate();
      return Response.ok("{\"deleted_orders\":" + orders
               + ",\"deleted_lines\":" + lines
               + ",\"unlinked\":" + unlinked + "}").build();
   }

   @GET
   @Path("/latency")
   @Produces(MediaType.APPLICATION_JSON)
   @ApiOperation("End-to-end fulfilment latency (placed->fulfilled) distribution, for SLO verification")
   public Response latency(@QueryParam("since") @DefaultValue("0") long since)
   {
      // Server-side measurement (no extra client load) of how fresh each order is:
      // time from placement to fulfilment. Pass ?since=<epochMs> to scope it to one
      // measurement window. Used to verify polling meets the freshness SLO.
      List<Long> ds = em.createQuery(
               "SELECT (o.fulfilledAt - o.placedAt) FROM PurchaseOrder o " +
               "WHERE o.fulfilledAt IS NOT NULL AND o.placedAt IS NOT NULL AND o.placedAt >= :since",
               Long.class)
               .setParameter("since", since)
               .getResultList();
      Collections.sort(ds);
      int n = ds.size();
      if (n == 0)
         return Response.ok("{\"n\":0}").build();
      double mean = 0;
      for (Long d : ds)
         mean += d;
      mean /= n;
      return Response.ok("{\"n\":" + n
               + ",\"min_ms\":" + ds.get(0)
               + ",\"mean_ms\":" + String.format(Locale.ROOT, "%.1f", mean)
               + ",\"p50_ms\":" + pct(ds, 50)
               + ",\"p95_ms\":" + pct(ds, 95)
               + ",\"p99_ms\":" + pct(ds, 99)
               + ",\"max_ms\":" + ds.get(n - 1) + "}").build();
   }

   private static long pct(List<Long> sorted, int p)
   {
      if (sorted.isEmpty())
         return 0;
      int idx = (int) Math.ceil(p / 100.0 * sorted.size()) - 1;
      if (idx < 0)
         idx = 0;
      if (idx >= sorted.size())
         idx = sorted.size() - 1;
      return sorted.get(idx);
   }

   private long countByStatus(String status)
   {
      return em.createQuery("SELECT COUNT(o) FROM PurchaseOrder o WHERE o.status = :status", Long.class)
               .setParameter("status", status)
               .getSingleResult();
   }
}
