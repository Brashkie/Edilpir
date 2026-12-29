!> Luz que devuelve una superficie metálica rugosa (GGX, Smith) si solo se cuenta el primer
!> rebote entre sus microfacetas. Lo que falta hasta 1 se pierde, y el render lo repone.
!>
!> Escribe la tabla `returned` de `crates/kernels/native/trace.zig`: una fila por rugosidad
!> y una columna por ángulo. Con un argumento, la escribe con otro número de lados.
!>
!>   gfortran -O3 -fopenmp -static tools/microfacetas.f90 tools/metal.f90 -o metal
program metal
   use microfacetas
   implicit none
   integer, parameter :: PASOS = 600
   integer :: lado, i, j
   real(dp), allocatable :: tabla(:, :)
   character(len=16) :: texto
   lado = 16
   if (command_argument_count() > 0) then
      call get_command_argument(1, texto)
      read (texto, *) lado
   end if
   allocate (tabla(lado, lado))
   !$omp parallel do collapse(2) schedule(dynamic)
   do j = 1, lado
      do i = 1, lado
         tabla(i, j) = devuelta(mirar(coseno_de(i, lado), alfa_de(j, lado)))
      end do
   end do
   do j = 1, lado
      write (texto, '(i0)') lado - 1
      print '("    .{ ", '//trim(texto)//'(f6.4, ", "), f6.4, " },")', tabla(:, j)
   end do

contains

   !> Media de lo que se ve de cada microfaceta visible.
   pure function devuelta(m) result(parte)
      type(vista), intent(in) :: m
      real(dp) :: parte, h(3), sale
      integer :: a, b
      parte = 0
      do a = 1, PASOS
         do b = 1, PASOS
            h = normal(m, a, b, PASOS)
            sale = 2*(m%seno*h(1) + m%coseno*h(3))*h(3) - m%coseno
            if (sale > 0) parte = parte + (1 + m%sombra)/(1 + m%sombra + lambda(sale, m%alfa))
         end do
      end do
      parte = parte/PASOS**2
   end function devuelta
end program metal
