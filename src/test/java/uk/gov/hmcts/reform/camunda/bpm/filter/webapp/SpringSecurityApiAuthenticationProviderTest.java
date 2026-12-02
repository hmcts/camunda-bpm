package uk.gov.hmcts.reform.camunda.bpm.filter.webapp;

import jakarta.servlet.http.HttpServletRequest;
import org.camunda.bpm.engine.AuthorizationService;
import org.camunda.bpm.engine.ProcessEngine;
import org.camunda.bpm.engine.authorization.Permissions;
import org.camunda.bpm.engine.authorization.Resources;
import org.camunda.bpm.engine.rest.security.auth.AuthenticationResult;
import org.junit.Assume;
import org.junit.ClassRule;
import org.junit.Test;
import org.junit.rules.ExternalResource;
import org.junit.rules.RuleChain;
import org.junit.runner.RunWith;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.mock.mockito.MockBean;
import org.springframework.core.env.ConfigurableEnvironment;
import org.springframework.core.env.MapPropertySource;
import org.springframework.mock.web.MockHttpServletRequest;
import org.springframework.test.annotation.DirtiesContext;
import org.springframework.test.context.TestPropertySource;
import org.springframework.test.context.junit4.SpringRunner;
import org.testcontainers.DockerClientFactory;
import org.testcontainers.containers.GenericContainer;
import org.testcontainers.containers.PostgreSQLContainer;
import uk.gov.hmcts.reform.authorisation.ServiceAuthorisationApi;
import uk.gov.hmcts.reform.authorisation.exceptions.InvalidTokenException;
import uk.gov.hmcts.reform.authorisation.filters.ServiceAuthFilter;
import uk.gov.hmcts.reform.authorisation.validators.AuthTokenValidator;
import uk.gov.hmcts.reform.camunda.bpm.CamundaApplication;
import uk.gov.hmcts.reform.camunda.bpm.filter.SpringSecurityApiAuthenticationProvider;

import java.util.Arrays;
import java.util.Map;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.Mockito.when;

@RunWith(SpringRunner.class)
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.MOCK,
    classes = CamundaApplication.class)
@TestPropertySource(locations = "classpath:application.yaml")
//**Add it to new tests only if needed.** Application startup fails with ENGINE-08043 when running multiple tests.
@DirtiesContext
public class SpringSecurityApiAuthenticationProviderTest {

    private static final GenericContainer postgreSQLContainer = new PostgreSQLContainer("postgres:11.4")
        .withDatabaseName("camunda")
        .withUsername("camunda")
        .withPassword("camunda").withExposedPorts(5432);

    // @ClassRule fires before @BeforeClass, so the container would start before any assumption
    // check could run. Using RuleChain ensures the outer ExternalResource (Docker check) executes
    // first — if Docker is unavailable the class is skipped before the container ever starts.
    @ClassRule
    public static RuleChain rules = RuleChain
        .outerRule(new ExternalResource() {
            @Override
            protected void before() {
                Assume.assumeTrue("Docker not available - skipping Testcontainers test",
                    DockerClientFactory.instance().isDockerAvailable());
            }
        })
        .around(postgreSQLContainer);

    public static final String TOKEN = "dummytoken";

    @Autowired
    private ProcessEngine processEngine;

    @Autowired
    private AuthorizationService authorizationService;

    @Autowired
    private ConfigurableEnvironment environment;

    @MockBean
    private ServiceAuthorisationApi serviceAuthorisationApi;

    @MockBean
    private AuthTokenValidator authTokenValidator;

    @Test
    public void shouldbe_Unauthorized_when_noHeader() {
        HttpServletRequest request = new MockHttpServletRequest();

        AuthenticationResult result = new SpringSecurityApiAuthenticationProvider().extractAuthenticatedUser(request,
            processEngine);
        assertThat(result.isAuthenticated()).isFalse();
    }

    @Test
    public void shouldbe_Unauthorized_when_s2sException() {
        MockHttpServletRequest request = new MockHttpServletRequest();
        request.addHeader(ServiceAuthFilter.AUTHORISATION,TOKEN);
        when(authTokenValidator.getServiceName(anyString())).thenThrow(InvalidTokenException.class);
        AuthenticationResult result = new SpringSecurityApiAuthenticationProvider().extractAuthenticatedUser(request,
            processEngine);
        assertThat(result.isAuthenticated()).isFalse();
    }

    @Test
    public void shouldbe_Unauthorized_when_serviceName_not_mapped() {
        MockHttpServletRequest request = new MockHttpServletRequest();
        request.addHeader(ServiceAuthFilter.AUTHORISATION,TOKEN);
        when(authTokenValidator.getServiceName(anyString())).thenReturn("unmapped");
        AuthenticationResult result = new SpringSecurityApiAuthenticationProvider().extractAuthenticatedUser(request,
            processEngine);
        assertThat(result.isAuthenticated()).isFalse();
    }

    @Test
    public void shouldbe_authorized_when_serviceName_mapped() {
        MockHttpServletRequest request = new MockHttpServletRequest();
        request.addHeader(ServiceAuthFilter.AUTHORISATION,TOKEN);
        when(authTokenValidator.getServiceName(anyString())).thenReturn("cmc-claim-store");
        AuthenticationResult result = new SpringSecurityApiAuthenticationProvider().extractAuthenticatedUser(request,
            processEngine);
        assertThat(result.isAuthenticated()).isTrue();
    }

    @Test
    public void shouldOnlyAuthenticateTheConfiguredRehearsalService() {
        String sourceName = "rehearsal-api-test";
        environment.getPropertySources().addFirst(new MapPropertySource(
            sourceName, Map.of("camunda.api.auth.allowed-service", "cmc-claim-store")
        ));
        try {
            MockHttpServletRequest request = new MockHttpServletRequest();
            request.addHeader(ServiceAuthFilter.AUTHORISATION, TOKEN);
            SpringSecurityApiAuthenticationProvider provider = new SpringSecurityApiAuthenticationProvider();

            when(authTokenValidator.getServiceName(anyString())).thenReturn("probate-service");
            assertThat(provider.extractAuthenticatedUser(request, processEngine).isAuthenticated()).isFalse();

            when(authTokenValidator.getServiceName(anyString())).thenReturn("cmc-claim-store");
            assertThat(provider.extractAuthenticatedUser(request, processEngine).isAuthenticated()).isTrue();
        } finally {
            environment.getPropertySources().remove(sourceName);
        }
    }

    @Test
    public void shouldbe_authorized_withRelevantLimitedPermissions_when_having_customGroupId() {
        MockHttpServletRequest request = new MockHttpServletRequest();
        request.addHeader(ServiceAuthFilter.AUTHORISATION,TOKEN);
        when(authTokenValidator.getServiceName(anyString())).thenReturn("probate-service");
        AuthenticationResult result = new SpringSecurityApiAuthenticationProvider().extractAuthenticatedUser(
            request, processEngine);
        String[] probateTestGroups = {"probate-test"};
        assertThat(result.isAuthenticated()).isTrue();
        assertThat(result.getGroups()).contains(probateTestGroups);
        assertThat(result.getTenants()).contains("probate");


        assertThat(authorizationService.isUserAuthorized("probate-service", Arrays.asList(probateTestGroups),
            Permissions.ALL, Resources.APPLICATION, "cockpit")).isFalse();
        assertThat(authorizationService.isUserAuthorized("probate-service",Arrays.asList(probateTestGroups),
            Permissions.ALL,  Resources.APPLICATION, "tasklist")).isFalse();
        assertThat(authorizationService.isUserAuthorized("probate-service",Arrays.asList(probateTestGroups),
            Permissions.ALL,  Resources.OPTIMIZE, "*")).isFalse();
        assertThat(authorizationService.isUserAuthorized("probate-service",Arrays.asList(probateTestGroups),
            Permissions.ALL, Resources.DECISION_DEFINITION, "*")).isTrue();
        assertThat(authorizationService.isUserAuthorized("probate-service",Arrays.asList(probateTestGroups),
            Permissions.ALL,  Resources.BATCH, "*")).isFalse();
        assertThat(authorizationService.isUserAuthorized("probate-service",Arrays.asList(probateTestGroups),
            Permissions.ALL,  Resources.PROCESS_INSTANCE, "*")).isFalse();
        assertThat(authorizationService.isUserAuthorized("probate-service",Arrays.asList(probateTestGroups),
            Permissions.ALL,  Resources.PROCESS_DEFINITION, "*")).isTrue();
        assertThat(authorizationService.isUserAuthorized("probate-service",Arrays.asList(probateTestGroups),
            Permissions.ALL,  Resources.TASK, "*")).isTrue();
        assertThat(authorizationService.isUserAuthorized("probate-service",Arrays.asList(probateTestGroups),
            Permissions.ALL,  Resources.DEPLOYMENT, "*")).isFalse();
    }

}
