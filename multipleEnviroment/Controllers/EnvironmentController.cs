using Microsoft.AspNetCore.Mvc;

namespace multipleEnviroment.Controllers
{
    [ApiController]
    [Route("api/[controller]")]
    public class EnvironmentController : ControllerBase
    {
        private readonly IConfiguration _configuration;

        public EnvironmentController(IConfiguration configuration)
        {
            _configuration = configuration;
        }

        // GET api/environment
        [HttpGet]
        public IActionResult Get()
        {
            var message = _configuration["Environment"] ?? "Environment value not configured";
            return Ok(new { environment = message });
        }
    }
}
