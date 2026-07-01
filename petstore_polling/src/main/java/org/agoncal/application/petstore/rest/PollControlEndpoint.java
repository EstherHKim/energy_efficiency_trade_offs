package org.agoncal.application.petstore.rest;

import io.swagger.annotations.Api;
import io.swagger.annotations.ApiOperation;
import org.agoncal.application.petstore.fulfillment.OrderPollingTimer;

import javax.ejb.EJB;
import javax.ejb.Stateless;
import javax.ws.rs.GET;
import javax.ws.rs.POST;
import javax.ws.rs.Path;
import javax.ws.rs.Produces;
import javax.ws.rs.QueryParam;
import javax.ws.rs.core.MediaType;
import javax.ws.rs.core.Response;

/**
 * VERSION A — POLLING control endpoint (experiment harness).
 *
 * Lets the SLO sweep change the polling interval at RUNTIME so a single warm JVM
 * can be measured across every freshness-SLO setting, instead of restarting the
 * server per setting (which reintroduces cold-start / JIT-warmup energy bias).
 *
 *   POST /rest/admin/poll-interval?ms=50   -> reschedule timer at 50 ms
 *   GET  /rest/admin/poll-interval         -> current interval
 */
@Stateless
@Path("/admin")
@Api("PollControl")
public class PollControlEndpoint
{
   @EJB
   private OrderPollingTimer pollingTimer;

   @POST
   @Path("/poll-interval")
   @Produces(MediaType.APPLICATION_JSON)
   @ApiOperation("Reschedule the DB polling timer at a new interval (ms) without restarting")
   public Response setPollInterval(@QueryParam("ms") long ms)
   {
      if (ms <= 0)
         return Response.status(Response.Status.BAD_REQUEST)
                  .entity("{\"error\":\"ms must be > 0\"}").build();
      pollingTimer.setInterval(ms);
      return Response.ok("{\"poll_interval_ms\":" + pollingTimer.getInterval() + "}").build();
   }

   @GET
   @Path("/poll-interval")
   @Produces(MediaType.APPLICATION_JSON)
   @ApiOperation("Returns the current DB polling interval (ms)")
   public Response getPollInterval()
   {
      return Response.ok("{\"poll_interval_ms\":" + pollingTimer.getInterval() + "}").build();
   }

   @POST
   @Path("/status-index")
   @Produces(MediaType.APPLICATION_JSON)
   @ApiOperation("Create (on=true) or drop (on=false) the status index at runtime, for the indexing-effect runs")
   public Response setStatusIndex(@QueryParam("on") boolean on)
   {
      pollingTimer.setStatusIndex(on);
      return Response.ok("{\"status_indexed\":" + pollingTimer.isStatusIndexed() + "}").build();
   }

   @GET
   @Path("/status-index")
   @Produces(MediaType.APPLICATION_JSON)
   @ApiOperation("Returns whether the PurchaseOrder.status index is currently present")
   public Response getStatusIndex()
   {
      return Response.ok("{\"status_indexed\":" + pollingTimer.isStatusIndexed() + "}").build();
   }
}
